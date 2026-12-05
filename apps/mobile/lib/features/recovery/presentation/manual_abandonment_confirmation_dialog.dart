import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:learnward_application/learnward_application.dart';
import 'package:learnward_design_system/learnward_design_system.dart';

/// High-friction, accessibility-first confirmation dialog for abandoning an
/// eligible local draft or pending reward command (`docs/27 §5.1, §8.3`,
/// `C1-I05`, `C1-I10`, `C1-I11`, `C1-20`, `C1-21`, `C1-29`).
///
/// - Never commits abandonment directly; returns `true` only when the parent
///   explicitly ticks the unchecked acknowledgement checkbox and confirms.
/// - Safe default initial focus rests on `Keep Local Copy` (cancel).
/// - Offers an inline `Export Before Abandoning` shortcut without deleting
///   local state.
class ManualAbandonmentConfirmationDialog extends StatefulWidget {
  const ManualAbandonmentConfirmationDialog({
    super.key,
    required this.itemTypeLabel,
    required this.itemTitle,
    required this.childDisplayLabel,
    required this.statusLabel,
    required this.timestampLabel,
    this.photoSummaryLabel,
    this.remoteEffectWarning,
    required this.onExportBeforeAbandoning,
  });

  final String itemTypeLabel;
  final String itemTitle;
  final String childDisplayLabel;
  final String statusLabel;
  final String timestampLabel;
  final String? photoSummaryLabel;
  final String? remoteEffectWarning;
  final Future<String> Function(ExportShareOriginRect? sharePositionOrigin)
  onExportBeforeAbandoning;

  @override
  State<ManualAbandonmentConfirmationDialog> createState() =>
      _ManualAbandonmentConfirmationDialogState();
}

class _ManualAbandonmentConfirmationDialogState
    extends State<ManualAbandonmentConfirmationDialog> {
  final GlobalKey _exportButtonKey = GlobalKey();
  bool _acknowledged = false;
  bool _isExporting = false;
  String? _exportFeedback;

  ExportShareOriginRect? _captureOriginRect(GlobalKey key) {
    final renderObject = key.currentContext?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return null;
    }
    final offset = renderObject.localToGlobal(Offset.zero);
    final size = renderObject.size;
    final rect = ExportShareOriginRect(
      left: offset.dx,
      top: offset.dy,
      width: size.width,
      height: size.height,
    );
    return rect.isValidNonZero ? rect : null;
  }

  Future<void> _handleExportShortcut() async {
    if (_isExporting) return;
    setState(() {
      _isExporting = true;
      _exportFeedback = null;
    });
    try {
      final originRect = _captureOriginRect(_exportButtonKey);
      final feedback = await widget.onExportBeforeAbandoning(originRect);
      if (!mounted) return;
      setState(() {
        _exportFeedback = feedback;
      });
      await SemanticsService.sendAnnouncement(
        View.of(context),
        feedback,
        Directionality.of(context),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isExporting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final canConfirm = _acknowledged && !_isExporting;

    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: AlertDialog(
        key: const Key('manual_abandonment_confirmation_dialog'),
        insetPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.lg,
        ),
        title: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.delete_outline,
              color: theme.colorScheme.error,
              semanticLabel: 'Permanent local deletion warning',
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                'Abandon Local Copy?',
                style: theme.textTheme.titleLarge,
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Exact item summary
                Container(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${widget.itemTypeLabel}: ${widget.itemTitle}',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        'Child: ${widget.childDisplayLabel}',
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        'Status: ${widget.statusLabel}',
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        'Timestamp: ${widget.timestampLabel}',
                        style: theme.textTheme.bodySmall,
                      ),
                      if (widget.photoSummaryLabel != null)
                        Text(
                          'Photos: ${widget.photoSummaryLabel}',
                          style: theme.textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                // Local-only caveat
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.info_outline,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: Text(
                        'This permanently removes only the local copy stored on this device. It does NOT modify or delete any record already saved on LearnWard servers.',
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),

                if (widget.remoteEffectWarning != null) ...[
                  const SizedBox(height: AppSpacing.sm),
                  Container(
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.cloud_done_outlined,
                          size: 18,
                          color: theme.colorScheme.onSecondaryContainer,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Expanded(
                          child: Text(
                            widget.remoteEffectWarning!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                const SizedBox(height: AppSpacing.md),

                // Export Before Abandoning shortcut
                Semantics(
                  button: true,
                  enabled: !_isExporting,
                  label: 'Export Before Abandoning',
                  hint: 'Creates a read-only local recovery bundle before deciding whether to delete this item.',
                  child: OutlinedButton.icon(
                    key: _exportButtonKey,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: _isExporting ? null : _handleExportShortcut,
                    icon: _isExporting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.archive_outlined, size: 18),
                    label: Text(
                      key: const Key('abandon_dialog_export_button'),
                      _isExporting
                          ? 'Exporting Local Bundle...'
                          : 'Export Before Abandoning',
                    ),
                  ),
                ),

                if (_exportFeedback != null) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _exportFeedback!,
                      key: const Key('abandon_dialog_export_feedback'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                ],

                const SizedBox(height: AppSpacing.md),

                // Unchecked acknowledgement checkbox
                Semantics(
                  toggled: _acknowledged,
                  label: 'Acknowledge permanent deletion of local copy on this device',
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: CheckboxListTile(
                      key: const Key('abandon_confirm_checkbox'),
                      value: _acknowledged,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      onChanged: _isExporting
                          ? null
                          : (checked) {
                              setState(() {
                                _acknowledged = checked ?? false;
                              });
                            },
                      title: Text(
                        'I understand this permanently deletes this local copy from this device and cannot be undone.',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          Wrap(
            alignment: WrapAlignment.end,
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              // Safe default initial focus: Keep Local Copy (Cancel)
              FocusTraversalOrder(
                order: const NumericFocusOrder(1),
                child: Semantics(
                  button: true,
                  label: 'Keep Local Copy',
                  hint: 'Cancels abandonment and preserves this local item.',
                  child: FilledButton.tonal(
                    key: const Key('abandon_dialog_cancel_button'),
                    autofocus: true,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: _isExporting
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: const Text('Keep Local Copy'),
                  ),
                ),
              ),
              FocusTraversalOrder(
                order: const NumericFocusOrder(2),
                child: Semantics(
                  button: true,
                  enabled: canConfirm,
                  label: 'Confirm Abandon Local Copy',
                  hint: canConfirm
                      ? 'Permanently deletes this local copy from the device.'
                      : 'Check the acknowledgement box first to enable permanent local deletion.',
                  child: FilledButton(
                    key: const Key('abandon_dialog_confirm_button'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                      backgroundColor: theme.colorScheme.error,
                      foregroundColor: theme.colorScheme.onError,
                    ),
                    onPressed: canConfirm
                        ? () => Navigator.of(context).pop(true)
                        : null,
                    child: const Text('Abandon Local Copy'),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
