import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../ports/manual_recovery_export_models.dart';

/// Strict PKZIP entry path validator (`docs/27 §5.2`, `C1-I20`, `C1-34`, `R44-04`).
///
/// Enforces:
/// - Non-empty ASCII-only characters (`^[a-zA-Z0-9_./-]+$`)
/// - Max length 128 characters
/// - Rejects leading/trailing `/`, duplicate `//`, `\`, `:`, control characters
///   (`U+0000`–`U+001F`, `U+007F`), non-ASCII & Unicode bidi overrides
/// - Rejects empty, `.` and `..` path segments
///
/// Returns the validated path verbatim or throws [ZipPathValidationException].
String validateSafeZipEntryPath(String rawPath) {
  if (rawPath.isEmpty) {
    throw ZipPathValidationException(
      entryPath: rawPath,
      reason: 'ZIP entry path cannot be empty.',
    );
  }
  if (rawPath.length > 128) {
    throw ZipPathValidationException(
      entryPath: rawPath,
      reason: 'ZIP entry path exceeds maximum length of 128 characters.',
    );
  }
  if (rawPath.startsWith('/') || rawPath.endsWith('/')) {
    throw ZipPathValidationException(
      entryPath: rawPath,
      reason:
          'ZIP entry path must be relative without leading or trailing slash.',
    );
  }
  if (rawPath.contains('\\')) {
    throw ZipPathValidationException(
      entryPath: rawPath,
      reason: 'ZIP entry path cannot contain backslashes.',
    );
  }
  if (rawPath.contains(':')) {
    throw ZipPathValidationException(
      entryPath: rawPath,
      reason: 'ZIP entry path cannot contain colons or drive prefixes.',
    );
  }
  if (rawPath.contains('//')) {
    throw ZipPathValidationException(
      entryPath: rawPath,
      reason: 'ZIP entry path cannot contain duplicate path separators.',
    );
  }

  for (var i = 0; i < rawPath.length; i++) {
    final code = rawPath.codeUnitAt(i);
    if (code <= 0x1F || code == 0x7F) {
      throw ZipPathValidationException(
        entryPath: rawPath,
        reason: 'ZIP entry path contains ASCII control character.',
      );
    }
    if (code == 0x200E ||
        code == 0x200F ||
        (code >= 0x202A && code <= 0x202E) ||
        (code >= 0x2066 && code <= 0x2069)) {
      throw ZipPathValidationException(
        entryPath: rawPath,
        reason:
            'ZIP entry path contains Unicode bidirectional override character.',
      );
    }
    if (code > 0x7F) {
      throw ZipPathValidationException(
        entryPath: rawPath,
        reason: 'ZIP entry path must contain ASCII characters only.',
      );
    }
    final isAllowed =
        (code >= 0x30 && code <= 0x39) || // 0-9
        (code >= 0x41 && code <= 0x5A) || // A-Z
        (code >= 0x61 && code <= 0x7A) || // a-z
        code == 0x5F || // _
        code == 0x2E || // .
        code == 0x2F || // /
        code == 0x2D; // -
    if (!isAllowed) {
      throw ZipPathValidationException(
        entryPath: rawPath,
        reason:
            'ZIP entry path contains disallowed character at index $i (codeUnit=$code).',
      );
    }
  }

  final segments = rawPath.split('/');
  for (final seg in segments) {
    if (seg.isEmpty || seg == '.' || seg == '..') {
      throw ZipPathValidationException(
        entryPath: rawPath,
        reason: 'ZIP entry path contains forbidden segment "$seg".',
      );
    }
  }

  return rawPath;
}

/// Standard IEEE 802.3 CRC-32 accumulator (polynomial `0xEDB88320`, reflected).
final class Crc32Accumulator {
  Crc32Accumulator();

  static final Uint32List _table = _buildTable();

  static Uint32List _buildTable() {
    final table = Uint32List(256);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c;
    }
    return table;
  }

  int _crc = 0xFFFFFFFF;

  void add(List<int> chunk, [int start = 0, int? end]) {
    final stop = end ?? chunk.length;
    var c = _crc;
    for (var i = start; i < stop; i++) {
      c = _table[(c ^ chunk[i]) & 0xFF] ^ (c >>> 8);
    }
    _crc = c;
  }

  int get value => (_crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;

  static int compute(List<int> bytes) {
    final acc = Crc32Accumulator()..add(bytes);
    return acc.value;
  }
}

/// Metadata recorded for a single written entry inside [ZipStoreBundleWriter].
final class WrittenZipEntryRecord {
  const WrittenZipEntryRecord({
    required this.entryPath,
    required this.byteLength,
    required this.crc32,
    required this.sha256Hex,
    required this.localHeaderOffset,
    required this.dosTime,
    required this.dosDate,
  });

  final String entryPath;
  final int byteLength;
  final int crc32;
  final String sha256Hex;
  final int localHeaderOffset;
  final int dosTime;
  final int dosDate;
}

/// Summary returned upon cleanly finalizing a [ZipStoreBundleWriter].
final class FinalizedZipBundle {
  const FinalizedZipBundle({
    required this.filePath,
    required this.totalArchiveBytes,
    required this.totalUncompressedBytes,
    required this.entries,
  });

  final String filePath;
  final int totalArchiveBytes;
  final int totalUncompressedBytes;
  final List<WrittenZipEntryRecord> entries;
}

final class _SingleDigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) {
    digest = data;
  }

  @override
  void close() {}
}

/// Pure-Dart streaming PKZIP Store-mode (`method 0`) writer conforming to
/// `learnward_local_export_v1` (`docs/27 §5.2`, `C1-I08`, `C1-I20`, `R44-04`).
///
/// Streams payloads directly to disk in 64 KiB chunks (`< 16 MiB` peak working
/// heap), computes IEEE CRC-32 and SHA-256 incrementally, validates every path
/// via [validateSafeZipEntryPath] with case-insensitive collision detection,
/// and enforces hard resource limits via [ExportBundleLimitExceededException].
final class ZipStoreBundleWriter {
  ZipStoreBundleWriter._(
    this._raf, {
    required this.outputPath,
    required this.limits,
    required DateTime modifiedAtUtc,
  }) : _dosTime = _encodeDosTime(modifiedAtUtc),
       _dosDate = _encodeDosDate(modifiedAtUtc);

  static const int _localFileHeaderSig = 0x04034B50;
  static const int _centralDirHeaderSig = 0x02014B50;
  static const int _eocdSig = 0x06054B50;
  static const int _versionNeeded = 20;
  static const int _versionMadeBy = 20;
  static const int _utf8BitFlag = 0x0800; // Bit 11: UTF-8 filename encoding
  static const int _storeMethod = 0;

  /// Creates a new staging ZIP file exclusively at [outputPath].
  factory ZipStoreBundleWriter.create({
    required String outputPath,
    ExportBundleLimits limits = const ExportBundleLimits(),
    DateTime? modifiedAtUtc,
  }) {
    final file = File(outputPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    file.createSync(exclusive: true);
    final raf = file.openSync(mode: FileMode.write);
    return ZipStoreBundleWriter._(
      raf,
      outputPath: outputPath,
      limits: limits,
      modifiedAtUtc: (modifiedAtUtc ?? DateTime.utc(2026, 1, 1)).toUtc(),
    );
  }

  final String outputPath;
  final RandomAccessFile _raf;
  final ExportBundleLimits limits;
  final int _dosTime;
  final int _dosDate;

  final Set<String> _seenLowerPaths = <String>{};
  final List<WrittenZipEntryRecord> _entries = <WrittenZipEntryRecord>[];
  int _totalUncompressedBytes = 0;
  bool _finalized = false;
  bool _closed = false;

  int get entryCount => _entries.length;
  int get totalUncompressedBytes => _totalUncompressedBytes;
  List<WrittenZipEntryRecord> get entries => List.unmodifiable(_entries);

  /// Adds an in-memory UTF-8 JSON or text entry (enforcing `maxJsonEntryBytes`).
  WrittenZipEntryRecord addJsonOrTextEntry({
    required String entryPath,
    required List<int> bytes,
  }) {
    _ensureOpen();
    final safePath = _validateAndReserveEntryPath(entryPath);
    if (bytes.length > limits.maxJsonEntryBytes) {
      throw ExportBundleLimitExceededException(
        limitKind: ExportBundleLimitKind.jsonEntryBytes,
        actualValue: bytes.length,
        maxAllowed: limits.maxJsonEntryBytes,
        entryPath: safePath,
        message: 'JSON/text entry exceeds maxJsonEntryBytes.',
      );
    }
    final projectedTotal = _totalUncompressedBytes + bytes.length;
    if (projectedTotal > limits.maxTotalBundleBytes) {
      throw ExportBundleLimitExceededException(
        limitKind: ExportBundleLimitKind.totalBundleBytes,
        actualValue: projectedTotal,
        maxAllowed: limits.maxTotalBundleBytes,
        entryPath: safePath,
        message:
            'Archive total uncompressed payload exceeds maxTotalBundleBytes.',
      );
    }

    final headerOffset = _raf.positionSync();
    final nameBytes = utf8.encode(safePath);
    final crcAcc = Crc32Accumulator();
    final shaSink = _SingleDigestSink();
    final shaConv = sha256.startChunkedConversion(shaSink);

    final chunkSize = limits.chunkSizeBytes;
    for (var offset = 0; offset < bytes.length; offset += chunkSize) {
      final end = (offset + chunkSize < bytes.length)
          ? offset + chunkSize
          : bytes.length;
      final slice = bytes is Uint8List
          ? Uint8List.sublistView(bytes, offset, end)
          : bytes.sublist(offset, end);
      crcAcc.add(slice);
      shaConv.add(slice);
    }
    shaConv.close();

    final crc32 = crcAcc.value;
    final sha256Hex = shaSink.digest!.toString();

    _writeLocalHeader(
      nameBytes: nameBytes,
      crc32: crc32,
      byteLength: bytes.length,
    );

    for (var offset = 0; offset < bytes.length; offset += chunkSize) {
      final end = (offset + chunkSize < bytes.length)
          ? offset + chunkSize
          : bytes.length;
      _raf.writeFromSync(bytes, offset, end);
    }

    _totalUncompressedBytes = projectedTotal;
    _seenLowerPaths.add(safePath.toLowerCase());
    final record = WrittenZipEntryRecord(
      entryPath: safePath,
      byteLength: bytes.length,
      crc32: crc32,
      sha256Hex: sha256Hex,
      localHeaderOffset: headerOffset,
      dosTime: _dosTime,
      dosDate: _dosDate,
    );
    _entries.add(record);
    return record;
  }

  /// Streams a binary payload from an already-open, positioned [RandomAccessFile]
  /// (`sourceRaf`, rewound to offset 0) directly into the ZIP archive in
  /// [ExportBundleLimits.chunkSizeBytes] chunks (default 64 KiB) with bounded
  /// memory, enforcing `maxEvidenceEntryBytes` and `maxTotalBundleBytes`.
  ///
  /// If [expectedByteLength] or [expectedSha256Hex] are supplied (e.g., from
  /// Pass 1 verification on the same open file descriptor), throws [StateError]
  /// immediately if the streamed bytes diverge (fail-closed TOCTOU defense).
  WrittenZipEntryRecord addStreamedFileEntry({
    required String entryPath,
    required RandomAccessFile sourceRaf,
    required int expectedByteLength,
    String? expectedSha256Hex,
    int? maxEntryBytesOverride,
    void Function(int bytesWrittenSoFar)? onChunkWrittenForTest,
  }) {
    _ensureOpen();
    final safePath = _validateAndReserveEntryPath(entryPath);
    final maxEntryBytes = maxEntryBytesOverride ?? limits.maxEvidenceEntryBytes;
    if (expectedByteLength < 0 || expectedByteLength > maxEntryBytes) {
      throw ExportBundleLimitExceededException(
        limitKind: ExportBundleLimitKind.evidenceEntryBytes,
        actualValue: expectedByteLength,
        maxAllowed: maxEntryBytes,
        entryPath: safePath,
        message: 'Evidence entry exceeds maxEvidenceEntryBytes.',
      );
    }
    final projectedTotal = _totalUncompressedBytes + expectedByteLength;
    if (projectedTotal > limits.maxTotalBundleBytes) {
      throw ExportBundleLimitExceededException(
        limitKind: ExportBundleLimitKind.totalBundleBytes,
        actualValue: projectedTotal,
        maxAllowed: limits.maxTotalBundleBytes,
        entryPath: safePath,
        message:
            'Archive total uncompressed payload exceeds maxTotalBundleBytes.',
      );
    }

    final headerOffset = _raf.positionSync();
    final nameBytes = utf8.encode(safePath);
    // Write local header placeholder (CRC-32 & sizes patched in place once streamed).
    _writeLocalHeader(nameBytes: nameBytes, crc32: 0, byteLength: 0);

    final chunkBuf = Uint8List(limits.chunkSizeBytes);
    final crcAcc = Crc32Accumulator();
    final shaSink = _SingleDigestSink();
    final shaConv = sha256.startChunkedConversion(shaSink);

    sourceRaf.setPositionSync(0);
    var totalRead = 0;
    while (true) {
      final n = sourceRaf.readIntoSync(chunkBuf, 0, chunkBuf.length);
      if (n <= 0) break;
      totalRead += n;
      if (totalRead > maxEntryBytes) {
        throw ExportBundleLimitExceededException(
          limitKind: ExportBundleLimitKind.evidenceEntryBytes,
          actualValue: totalRead,
          maxAllowed: maxEntryBytes,
          entryPath: safePath,
          message: 'Streamed evidence entry grew beyond maxEvidenceEntryBytes.',
        );
      }
      if (_totalUncompressedBytes + totalRead > limits.maxTotalBundleBytes) {
        throw ExportBundleLimitExceededException(
          limitKind: ExportBundleLimitKind.totalBundleBytes,
          actualValue: _totalUncompressedBytes + totalRead,
          maxAllowed: limits.maxTotalBundleBytes,
          entryPath: safePath,
          message: 'Streamed archive payload grew beyond maxTotalBundleBytes.',
        );
      }
      crcAcc.add(chunkBuf, 0, n);
      shaConv.add(Uint8List.sublistView(chunkBuf, 0, n));
      _raf.writeFromSync(chunkBuf, 0, n);
      onChunkWrittenForTest?.call(totalRead);
    }
    shaConv.close();

    final actualSha = shaSink.digest!.toString();
    if (totalRead != expectedByteLength) {
      throw StateError(
        'TOCTOU byte-length mismatch while streaming "$safePath": expected $expectedByteLength, read $totalRead.',
      );
    }
    if (expectedSha256Hex != null && actualSha != expectedSha256Hex) {
      throw StateError(
        'TOCTOU SHA-256 mismatch while streaming "$safePath": file contents changed between verification and archive write.',
      );
    }

    final crc32 = crcAcc.value;
    final endOffset = _raf.positionSync();
    // Patch CRC-32, compressed size, and uncompressed size in Local File Header.
    final patch = ByteData(12)
      ..setUint32(0, crc32, Endian.little)
      ..setUint32(4, totalRead, Endian.little)
      ..setUint32(8, totalRead, Endian.little);
    _raf.setPositionSync(headerOffset + 14);
    _raf.writeFromSync(patch.buffer.asUint8List());
    _raf.setPositionSync(endOffset);

    _totalUncompressedBytes += totalRead;
    _seenLowerPaths.add(safePath.toLowerCase());
    final record = WrittenZipEntryRecord(
      entryPath: safePath,
      byteLength: totalRead,
      crc32: crc32,
      sha256Hex: actualSha,
      localHeaderOffset: headerOffset,
      dosTime: _dosTime,
      dosDate: _dosDate,
    );
    _entries.add(record);
    return record;
  }

  /// Writes the Central Directory and End of Central Directory records, flushes
  /// synchronously to disk (`flushSync()`), and closes the file handle.
  FinalizedZipBundle finalize() {
    _ensureOpen();
    final cdStartOffset = _raf.positionSync();

    for (final entry in _entries) {
      final nameBytes = utf8.encode(entry.entryPath);
      final header = ByteData(46)
        ..setUint32(0, _centralDirHeaderSig, Endian.little)
        ..setUint16(4, _versionMadeBy, Endian.little)
        ..setUint16(6, _versionNeeded, Endian.little)
        ..setUint16(8, _utf8BitFlag, Endian.little)
        ..setUint16(10, _storeMethod, Endian.little)
        ..setUint16(12, entry.dosTime, Endian.little)
        ..setUint16(14, entry.dosDate, Endian.little)
        ..setUint32(16, entry.crc32, Endian.little)
        ..setUint32(20, entry.byteLength, Endian.little)
        ..setUint32(24, entry.byteLength, Endian.little)
        ..setUint16(28, nameBytes.length, Endian.little)
        ..setUint16(30, 0, Endian.little) // extra field length
        ..setUint16(32, 0, Endian.little) // file comment length
        ..setUint16(34, 0, Endian.little) // disk number start
        ..setUint16(36, 0, Endian.little) // internal file attributes
        ..setUint32(38, 0, Endian.little) // external file attributes
        ..setUint32(42, entry.localHeaderOffset, Endian.little);
      _raf.writeFromSync(header.buffer.asUint8List());
      _raf.writeFromSync(nameBytes);
    }

    final cdEndOffset = _raf.positionSync();
    final cdSize = cdEndOffset - cdStartOffset;

    final eocd = ByteData(22)
      ..setUint32(0, _eocdSig, Endian.little)
      ..setUint16(4, 0, Endian.little) // disk number
      ..setUint16(6, 0, Endian.little) // start disk
      ..setUint16(8, _entries.length, Endian.little)
      ..setUint16(10, _entries.length, Endian.little)
      ..setUint32(12, cdSize, Endian.little)
      ..setUint32(16, cdStartOffset, Endian.little)
      ..setUint16(20, 0, Endian.little); // comment length
    _raf.writeFromSync(eocd.buffer.asUint8List());

    _raf.flushSync();
    final totalArchiveBytes = _raf.lengthSync();
    _raf.closeSync();
    _finalized = true;
    _closed = true;

    return FinalizedZipBundle(
      filePath: outputPath,
      totalArchiveBytes: totalArchiveBytes,
      totalUncompressedBytes: _totalUncompressedBytes,
      entries: List.unmodifiable(_entries),
    );
  }

  /// Closes the file handle and deletes the incomplete staging file on abort.
  void abortAndDelete() {
    if (!_closed) {
      try {
        _raf.closeSync();
      } catch (_) {}
      _closed = true;
    }
    if (!_finalized) {
      try {
        final file = File(outputPath);
        if (file.existsSync()) {
          file.deleteSync();
        }
      } catch (_) {}
    }
  }

  void _ensureOpen() {
    if (_closed || _finalized) {
      throw StateError('ZipStoreBundleWriter is already closed or finalized.');
    }
  }

  String _validateAndReserveEntryPath(String rawPath) {
    final safePath = validateSafeZipEntryPath(rawPath);
    if (_entries.length >= limits.maxEntryCount) {
      throw ExportBundleLimitExceededException(
        limitKind: ExportBundleLimitKind.entryCount,
        actualValue: _entries.length + 1,
        maxAllowed: limits.maxEntryCount,
        entryPath: safePath,
        message: 'Archive entry count exceeds maxEntryCount.',
      );
    }
    if (_seenLowerPaths.contains(safePath.toLowerCase())) {
      throw ZipPathValidationException(
        entryPath: safePath,
        reason: 'Duplicate or case-colliding ZIP entry path.',
      );
    }
    return safePath;
  }

  void _writeLocalHeader({
    required List<int> nameBytes,
    required int crc32,
    required int byteLength,
  }) {
    final header = ByteData(30)
      ..setUint32(0, _localFileHeaderSig, Endian.little)
      ..setUint16(4, _versionNeeded, Endian.little)
      ..setUint16(6, _utf8BitFlag, Endian.little)
      ..setUint16(8, _storeMethod, Endian.little)
      ..setUint16(10, _dosTime, Endian.little)
      ..setUint16(12, _dosDate, Endian.little)
      ..setUint32(14, crc32, Endian.little)
      ..setUint32(18, byteLength, Endian.little)
      ..setUint32(22, byteLength, Endian.little)
      ..setUint16(26, nameBytes.length, Endian.little)
      ..setUint16(28, 0, Endian.little);
    _raf.writeFromSync(header.buffer.asUint8List());
    _raf.writeFromSync(nameBytes);
  }

  static int _encodeDosTime(DateTime utc) {
    final sec = (utc.second ~/ 2).clamp(0, 29);
    final min = utc.minute.clamp(0, 59);
    final hour = utc.hour.clamp(0, 23);
    return (hour << 11) | (min << 5) | sec;
  }

  static int _encodeDosDate(DateTime utc) {
    final year = (utc.year - 1980).clamp(0, 127);
    final month = utc.month.clamp(1, 12);
    final day = utc.day.clamp(1, 31);
    return (year << 9) | (month << 5) | day;
  }
}

/// Verified entry metadata parsed by [ZipStoreArchiveVerifier].
final class VerifiedZipEntry {
  const VerifiedZipEntry({
    required this.entryPath,
    required this.byteLength,
    required this.crc32,
    required this.sha256Hex,
    required this.dataOffset,
  });

  final String entryPath;
  final int byteLength;
  final int crc32;
  final String sha256Hex;
  final int dataOffset;
}

/// Result of independent streaming PKZIP re-read verification.
final class VerifiedZipArchive {
  const VerifiedZipArchive({
    required this.filePath,
    required this.archiveByteLength,
    required this.archiveSha256Hex,
    required this.totalUncompressedBytes,
    required this.entries,
  });

  final String filePath;
  final int archiveByteLength;
  final String archiveSha256Hex;
  final int totalUncompressedBytes;
  final List<VerifiedZipEntry> entries;

  VerifiedZipEntry? findEntry(String entryPath) {
    for (final e in entries) {
      if (e.entryPath == entryPath) return e;
    }
    return null;
  }
}

/// Independent pure-Dart streaming PKZIP Store-mode parser & verifier
/// (`docs/27 §5.2`, `C1-I08`, `C1-11`).
///
/// Re-reads a finalized `.tmp` or `.zip` archive in bounded 64 KiB chunks,
/// verifies EOCD, Central Directory, Local File Headers, path safety,
/// case-insensitive uniqueness, per-entry CRC-32 & SHA-256, and whole-archive
/// SHA-256 without loading the entire archive into RAM.
abstract final class ZipStoreArchiveVerifier {
  static const int _localSig = 0x04034B50;
  static const int _cdSig = 0x02014B50;
  static const int _eocdSig = 0x06054B50;

  static VerifiedZipArchive verifyFile(
    String zipFilePath, {
    int chunkSizeBytes = ExportBundleLimits.defaultChunkSizeBytes,
  }) {
    final file = File(zipFilePath);
    if (!file.existsSync()) {
      throw FormatException('ZIP archive does not exist: $zipFilePath');
    }
    final raf = file.openSync(mode: FileMode.read);
    try {
      final fileLength = raf.lengthSync();
      if (fileLength < 22) {
        throw const FormatException(
          'File is smaller than minimum PKZIP EOCD (22 bytes).',
        );
      }

      // Compute whole-archive SHA-256 in bounded streaming chunks.
      final archiveShaSink = _SingleDigestSink();
      final archiveShaConv = sha256.startChunkedConversion(archiveShaSink);
      final chunkBuf = Uint8List(chunkSizeBytes);
      raf.setPositionSync(0);
      var hashedTotal = 0;
      while (hashedTotal < fileLength) {
        final toRead = (fileLength - hashedTotal) < chunkBuf.length
            ? (fileLength - hashedTotal)
            : chunkBuf.length;
        final n = raf.readIntoSync(chunkBuf, 0, toRead);
        if (n <= 0) break;
        archiveShaConv.add(Uint8List.sublistView(chunkBuf, 0, n));
        hashedTotal += n;
      }
      archiveShaConv.close();
      if (hashedTotal != fileLength) {
        throw const FormatException(
          'Truncated read while hashing ZIP archive.',
        );
      }

      // Read EOCD (we write 0-byte archive comment, so EOCD is at fileLength - 22;
      // also scan last 64 KiB for general PKZIP compatibility).
      final tailSize = fileLength < 65557 ? fileLength : 65557;
      final tailStart = fileLength - tailSize;
      raf.setPositionSync(tailStart);
      final tailBytes = raf.readSync(tailSize);
      final tailView = ByteData.sublistView(tailBytes);

      var eocdRel = -1;
      for (var i = tailSize - 22; i >= 0; i--) {
        if (tailView.getUint32(i, Endian.little) == _eocdSig) {
          final commentLen = tailView.getUint16(i + 20, Endian.little);
          if (i + 22 + commentLen == tailSize) {
            eocdRel = i;
            break;
          }
        }
      }
      if (eocdRel < 0) {
        throw const FormatException(
          'PKZIP End of Central Directory signature not found.',
        );
      }

      final diskNum = tailView.getUint16(eocdRel + 4, Endian.little);
      final cdDisk = tailView.getUint16(eocdRel + 6, Endian.little);
      final entriesOnDisk = tailView.getUint16(eocdRel + 8, Endian.little);
      final totalEntries = tailView.getUint16(eocdRel + 10, Endian.little);
      final cdSize = tailView.getUint32(eocdRel + 12, Endian.little);
      final cdOffset = tailView.getUint32(eocdRel + 16, Endian.little);

      if (diskNum != 0 || cdDisk != 0 || entriesOnDisk != totalEntries) {
        throw const FormatException(
          'Multi-disk PKZIP archives are unsupported.',
        );
      }
      if (cdOffset + cdSize > tailStart + eocdRel) {
        throw const FormatException(
          'Central Directory bounds exceed archive size.',
        );
      }

      final seenLower = <String>{};
      final verifiedEntries = <VerifiedZipEntry>[];
      var totalUncompressed = 0;

      var cursor = cdOffset;
      for (var i = 0; i < totalEntries; i++) {
        if (cursor + 46 > cdOffset + cdSize) {
          throw const FormatException('Truncated Central Directory entry.');
        }
        raf.setPositionSync(cursor);
        final cdFixed = raf.readSync(46);
        final cdData = ByteData.sublistView(cdFixed);
        if (cdData.getUint32(0, Endian.little) != _cdSig) {
          throw const FormatException(
            'Invalid Central Directory entry signature.',
          );
        }
        final bitFlag = cdData.getUint16(8, Endian.little);
        final method = cdData.getUint16(10, Endian.little);
        final cdCrc = cdData.getUint32(16, Endian.little);
        final cdCompSize = cdData.getUint32(20, Endian.little);
        final cdUncompSize = cdData.getUint32(24, Endian.little);
        final nameLen = cdData.getUint16(28, Endian.little);
        final extraLen = cdData.getUint16(30, Endian.little);
        final commentLen = cdData.getUint16(32, Endian.little);
        final localOffset = cdData.getUint32(42, Endian.little);

        if (method != 0) {
          throw FormatException('Unsupported ZIP compression method: $method.');
        }
        if ((bitFlag & 0x0800) == 0) {
          throw const FormatException(
            'ZIP entry missing UTF-8 filename flag (bit 11).',
          );
        }
        if (cdCompSize != cdUncompSize) {
          throw const FormatException(
            'Store-mode ZIP entry compressed/uncompressed size mismatch.',
          );
        }

        final nameBytes = raf.readSync(nameLen);
        final entryPath = validateSafeZipEntryPath(utf8.decode(nameBytes));
        if (!seenLower.add(entryPath.toLowerCase())) {
          throw ZipPathValidationException(
            entryPath: entryPath,
            reason: 'Case-colliding duplicate entry in ZIP Central Directory.',
          );
        }
        cursor += 46 + nameLen + extraLen + commentLen;

        // Cross-check Local File Header at localOffset.
        if (localOffset + 30 > cdOffset) {
          throw const FormatException(
            'Local File Header offset out of bounds.',
          );
        }
        raf.setPositionSync(localOffset);
        final lfhFixed = raf.readSync(30);
        final lfhData = ByteData.sublistView(lfhFixed);
        if (lfhData.getUint32(0, Endian.little) != _localSig) {
          throw const FormatException('Invalid Local File Header signature.');
        }
        final lfhMethod = lfhData.getUint16(8, Endian.little);
        final lfhCrc = lfhData.getUint32(14, Endian.little);
        final lfhComp = lfhData.getUint32(18, Endian.little);
        final lfhUncomp = lfhData.getUint32(22, Endian.little);
        final lfhNameLen = lfhData.getUint16(26, Endian.little);
        final lfhExtraLen = lfhData.getUint16(28, Endian.little);
        final lfhName = utf8.decode(raf.readSync(lfhNameLen));

        if (lfhName != entryPath ||
            lfhMethod != 0 ||
            lfhCrc != cdCrc ||
            lfhComp != cdCompSize ||
            lfhUncomp != cdUncompSize) {
          throw FormatException(
            'Local File Header mismatch against Central Directory for "$entryPath".',
          );
        }

        final dataOffset = localOffset + 30 + lfhNameLen + lfhExtraLen;
        if (dataOffset + cdCompSize > cdOffset) {
          throw FormatException('Entry data bounds overflow for "$entryPath".');
        }

        // Stream payload in bounded chunks verifying CRC-32 & computing SHA-256.
        raf.setPositionSync(dataOffset);
        final crcAcc = Crc32Accumulator();
        final entryShaSink = _SingleDigestSink();
        final entryShaConv = sha256.startChunkedConversion(entryShaSink);
        var remaining = cdCompSize;
        while (remaining > 0) {
          final step = remaining < chunkBuf.length
              ? remaining
              : chunkBuf.length;
          final n = raf.readIntoSync(chunkBuf, 0, step);
          if (n <= 0) {
            throw FormatException(
              'Unexpected EOF reading ZIP entry "$entryPath".',
            );
          }
          crcAcc.add(chunkBuf, 0, n);
          entryShaConv.add(Uint8List.sublistView(chunkBuf, 0, n));
          remaining -= n;
        }
        entryShaConv.close();

        if (crcAcc.value != cdCrc) {
          throw FormatException(
            'CRC-32 verification failed for "$entryPath": expected 0x${cdCrc.toRadixString(16)}, actual 0x${crcAcc.value.toRadixString(16)}.',
          );
        }

        totalUncompressed += cdUncompSize;
        verifiedEntries.add(
          VerifiedZipEntry(
            entryPath: entryPath,
            byteLength: cdUncompSize,
            crc32: cdCrc,
            sha256Hex: entryShaSink.digest!.toString(),
            dataOffset: dataOffset,
          ),
        );
      }

      if (cursor != cdOffset + cdSize) {
        throw const FormatException(
          'Central Directory trailing bytes mismatch.',
        );
      }

      return VerifiedZipArchive(
        filePath: zipFilePath,
        archiveByteLength: fileLength,
        archiveSha256Hex: archiveShaSink.digest!.toString(),
        totalUncompressedBytes: totalUncompressed,
        entries: List.unmodifiable(verifiedEntries),
      );
    } finally {
      raf.closeSync();
    }
  }

  /// Extracts exact bytes of [entryPath] from a verified Store-mode ZIP file.
  static Uint8List readEntryBytes(String zipFilePath, String entryPath) {
    final verified = verifyFile(zipFilePath);
    final entry = verified.findEntry(entryPath);
    if (entry == null) {
      throw StateError('ZIP entry "$entryPath" not found in $zipFilePath.');
    }
    final raf = File(zipFilePath).openSync(mode: FileMode.read);
    try {
      raf.setPositionSync(entry.dataOffset);
      return raf.readSync(entry.byteLength);
    } finally {
      raf.closeSync();
    }
  }
}
