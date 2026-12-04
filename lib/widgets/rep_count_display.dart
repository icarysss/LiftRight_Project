import 'package:flutter/material.dart';
import '../theme/app_colors_enhanced.dart';

/// Big rep-count readout (number + " / target reps" + progress bar), shared
/// by every screen that tracks reps against a target so they all show the
/// exact same widget instead of each screen growing its own slightly
/// different rep counter (see ActiveWorkoutScreen and
/// PreFatigueValidationReadinessScreen, the two current callers).
class RepCountDisplay extends StatelessWidget {
  const RepCountDisplay({
    super.key,
    required this.count,
    required this.target,
    required this.textColor,
    this.sideLabel,
  });

  final int count;
  final int target;
  final Color textColor;

  /// null for a single combined counter; 'LEFT'/'RIGHT' etc. when shown
  /// side-by-side for two independently-tracked channels.
  final String? sideLabel;

  @override
  Widget build(BuildContext context) {
    final reached = target != 0 && count >= target;
    final progress = target == 0 ? 0.0 : (count / target).clamp(0.0, 1.0);
    final accentColor = reached ? AppColorsEnhanced.successGreen : AppColorsEnhanced.primaryRed;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (sideLabel != null) ...[
          Text(
            sideLabel!,
            style: TextStyle(fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w700, color: textColor.withValues(alpha: 0.5)),
          ),
          const SizedBox(height: 4),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              '$count',
              style: TextStyle(fontSize: sideLabel != null ? 36 : 48, fontWeight: FontWeight.w800, color: accentColor),
            ),
            Text(
              ' / $target reps',
              style: TextStyle(fontSize: sideLabel != null ? 14 : 18, fontWeight: FontWeight.w600, color: textColor.withValues(alpha: 0.6)),
            ),
          ],
        ),
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: LinearProgressIndicator(
            value: progress,
            minHeight: 8,
            backgroundColor: textColor.withValues(alpha: 0.08),
            color: accentColor,
          ),
        ),
      ],
    );
  }
}
