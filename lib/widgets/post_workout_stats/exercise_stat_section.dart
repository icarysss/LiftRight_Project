import 'package:flutter/material.dart';
import '../../models/post_workout_stats_data.dart';
import 'slate_palette.dart';

/// One body-region section (a list of exercise rows) shared by
/// [FormSuccessWidget] and [MuscleStrainWidget] - the two views are
/// structurally identical (a list of name/percentage/remarks/icon rows),
/// differing only in the percentage's label and accent color. The old graph
/// placeholder at the top of each section was removed - it was a static
/// mock that conveyed nothing, so it's gone rather than left as visual noise.
class ExerciseStatSection extends StatelessWidget {
  const ExerciseStatSection({
    super.key,
    required this.title,
    required this.stats,
    required this.percentLabel,
    required this.accentColor,
    required this.isDarkMode,
  });

  /// e.g. "UPPER BODY" / "LOWER BODY".
  final String title;
  final List<ExerciseStat> stats;

  /// e.g. "SUCCESS %" / "STRAIN %".
  final String percentLabel;

  /// Color used for the prominent percentage figure - kept distinct between
  /// Form Success (green-leaning) and Muscle Strain (amber-leaning) so the
  /// two views stay visually distinguishable even though the layout is
  /// shared.
  final Color accentColor;
  final bool isDarkMode;

  @override
  Widget build(BuildContext context) {
    final textPrimary = SlatePalette.textPrimary(isDarkMode);
    final textSecondary = SlatePalette.textSecondary(isDarkMode);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: textSecondary,
          ),
        ),
        const SizedBox(height: 12),
        if (stats.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'No data recorded for this region yet.',
              style: TextStyle(fontSize: 13, color: textSecondary),
            ),
          )
        else
          Column(
            children: [
              for (final stat in stats) ...[
                _buildExerciseRow(stat, textPrimary, textSecondary),
                if (stat != stats.last) const SizedBox(height: 12),
              ],
            ],
          ),
      ],
    );
  }

  Widget _buildExerciseRow(ExerciseStat stat, Color textPrimary, Color textSecondary) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: SlatePalette.surface(isDarkMode),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: SlatePalette.border(isDarkMode)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  stat.exerciseName,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: textPrimary),
                ),
                const SizedBox(height: 4),
                Text(
                  '${stat.percentage.round()}% $percentLabel',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: accentColor),
                ),
                const SizedBox(height: 4),
                Text(
                  stat.remarks,
                  style: TextStyle(fontSize: 12, color: textSecondary, height: 1.3),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: SlatePalette.subtleFill(isDarkMode),
              borderRadius: BorderRadius.circular(10),
            ),
            alignment: Alignment.center,
            child: Icon(stat.imagePlaceholder, size: 22, color: textSecondary),
          ),
        ],
      ),
    );
  }
}
