import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../theme/app_colors_enhanced.dart';
import '../services/accessibility_service.dart';
import '../services/ai_service.dart';
import '../services/dataset_recorder.dart';
import '../services/emg_rep_detector.dart';
import '../services/exercise_rep_thresholds.dart';
import '../services/rep_form_summary.dart';
import '../services/rep_phase_tracker.dart';
import '../services/form_ai/form_ai_engine.dart';
import '../services/form_ai/form_ai_models.dart';
import '../hardware/ble/ble_service.dart';
import '../widgets/live_tracking_feed.dart';

class ActiveWorkoutScreen extends StatefulWidget {
  const ActiveWorkoutScreen({
    super.key,
    required this.exerciseName,
    required this.targetSets,
    required this.targetReps,
    required this.targetWeight,
    required this.sessionId,
    required this.setId,
  });

  final String exerciseName;
  final int targetSets;
  final int targetReps;
  final double targetWeight;
  final int sessionId;
  final int setId;

  @override
  State<ActiveWorkoutScreen> createState() => _ActiveWorkoutScreenState();
}

class _ActiveWorkoutScreenState extends State<ActiveWorkoutScreen>
    with SingleTickerProviderStateMixin {
  late final RepThresholds _thresholds = ExerciseRepThresholds.forExercise(widget.exerciseName);
  // Arm-side selector only matters for upper-body (arm) exercises - the two
  // physical units are always arm+leg for squat/deadlift regardless of this.
  // Testing is currently unilateral with a single working arm-band pair,
  // which is always wired to report as the 'master' unit in the combined
  // BLE packet no matter which physical arm it's strapped to - that's a
  // fixed hardware identity, not something the app reassigns. So this is a
  // *label* only ("which arm is the one connected band on right now"), not
  // a channel selector - detection always reads the one connected unit
  // (see ExerciseRepThresholds.connectedArmUnitPrefix). Changing it just
  // relabels the live feed and the JSON export's field names/tag; it never
  // resets the in-progress rep count.
  ArmSide _armSide = ArmSide.left;
  bool get _armSideSelectable => !_thresholds.isLowerBody;

  // IMU-driven: angle-threshold state machine that segments the raw sample
  // stream into per-rep buckets and computes each rep's RepFormSummary
  // (ROM/tempo/sway/engagement). It's kept ONLY for that segmentation +
  // form-summary role (the JSON export's `reps` map and the live-coach
  // snapshot) - it no longer owns the displayed rep count. The rep count
  // shown everywhere now comes from [_formAi] instead, so the number under
  // the limb figure matches the "Rep N · Form check" verdict banner exactly
  // (both read the one FormAiEngine segmenter, so they can never diverge).
  late final RepPhaseTracker _tracker = RepPhaseTracker(thresholds: _thresholds);
  // EMG-driven: onset/offset hysteresis on the EMG envelope. NOT used for rep
  // counting anymore (no counter in this app is EMG-driven) - retained only
  // for the active/resting voice cue (its .phase) and the EMG-diagnostic
  // fields in the AI coach snapshot / JSON export.
  late final EmgRepDetector _emgDetectorLeft = EmgRepDetector(thresholds: _thresholds);
  late final String _emgField = ExerciseRepThresholds.emgFieldFor(_thresholds);
  late final String _jointAngleField = ExerciseRepThresholds.jointAngleFieldFor(_thresholds);

  // Per-packet CSV dataset recorder for AI-training data capture (separate
  // from the JSON export above) - a distinct 100Hz consumer, same pattern as
  // _tracker/_emgDetectorLeft, so it owns its own robust dataset rep_number
  // instead of sharing either existing rep counter.
  late final DatasetRecorder _recorder = DatasetRecorder(
    sessionId: widget.sessionId,
    exerciseName: widget.exerciseName,
    thresholds: _thresholds,
    limbSide: () => _armSideSelectable ? _armSide.name : 'leg',
  );
  Timer? _flushTimer;
  double _lastEmgValue = 0;
  double _lastJointAngle = 0;
  int _currentSet = 1;

  // On-device tier-1 (ROM rules) + tier-2 (RF) form engine. Runs entirely on
  // the phone from the same BLE telemetry the other consumers already receive;
  // emits a per-rep verdict that drives the visual form banner below and, on a
  // bad verdict, a hardware motor pulse (see _handleSample) - distinct from
  // LiveTrackingFeed's own phone-side per-frame buzz on entering "bad" mid-rep.
  // Null for exercises that aren't one of the four tracked movements. Loaded
  // async in initState; until then, and for unmatched exercises, no verdict
  // is produced.
  final FormAiModels _formAiModels = FormAiModels.instance;
  FormAiEngine? _formAi;
  FormVerdict? _lastVerdict;

  // Live AI Coach: periodic snapshot of the same IMU/EMG state already
  // being updated by _handleSample below (nothing about the BLE stream or
  // sample handling itself changes) sent to the backend for a short
  // real-time coaching cue. Separate from _buildPayload's full per-rep
  // recording export - this is a lightweight, lossy snapshot, not a record.
  static const Duration _aiInsightInterval = Duration(seconds: 6);
  Timer? _aiInsightTimer;
  String? _liveCoachMessage;
  String _liveCoachSeverity = 'good';
  bool _isFetchingInsight = false;

  // Voice side of the Live AI Coach - announces active/resting phase
  // changes and speaks new coaching cues aloud. Deliberately only wired up
  // here, not on the pre-fatigue/readiness screen, even though that screen
  // also drives an EmgRepDetector through the same resting/active phases -
  // voice feedback there would talk over the MVC hold/baseline-rep
  // instructions that screen is already giving.
  EmgActivityPhase _lastAnnouncedEmgPhase = EmgActivityPhase.resting;

  // Screen-edge color flash on each completed rep's verdict - a peripheral-
  // vision-catchable cue that doesn't depend on the viewer noticing the small
  // banner/limb-indicator color, for panelists who found those too easy to
  // miss mid-lift. _flashController's value 0->1 over _flashDuration is read
  // as an opacity that fades OUT (1 - value), so triggering resets it to 0
  // and forwards - a repeat trigger before the fade finishes just restarts
  // the fade rather than stacking animations.
  late final AnimationController _flashController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 550),
  );
  Color _flashColor = AppColorsEnhanced.errorRed;

  @override
  void initState() {
    super.initState();
    _aiInsightTimer = Timer.periodic(_aiInsightInterval, (_) => _fetchLiveCoachInsight());
    // Flush sealed reps to disk periodically so a long session isn't held
    // entirely in RAM - keeps a small editable tail (see DatasetRecorder.
    // flushPending) so a just-finished rep can still be flagged.
    _flushTimer = Timer.periodic(const Duration(seconds: 3), (_) => _recorder.flushPending());
    _initFormAi();
  }

  /// Triggers the screen-edge flash for the rep verdict that just landed -
  /// called from _handleSample alongside the hardware motor pulse, on the
  /// same per-rep verdict (not LiveTrackingFeed's separate mid-rep buzz).
  void _triggerFormFlash(bool good) {
    _flashColor = good ? AppColorsEnhanced.successGreen : AppColorsEnhanced.errorRed;
    _flashController
      ..stop()
      ..value = 0
      ..forward();
  }

  /// Stand up the on-device form engine for this exercise. Loads the tier-2
  /// model assets once (fast, local) then builds the engine; squat/RDL get a
  /// tier-1-only engine (no model). Exercises outside the four tracked
  /// movements leave [_formAi] null (no verdicts).
  Future<void> _initFormAi() async {
    final exercise = formExerciseFromName(widget.exerciseName);
    if (exercise == null) return;
    await _formAiModels.ensureLoaded();
    if (!mounted) return;
    setState(() {
      _formAi = FormAiEngine(
        exercise: exercise,
        tier2Model: _formAiModels.forExercise(exercise),
      );
    });
  }

  @override
  void dispose() {
    _aiInsightTimer?.cancel();
    _flushTimer?.cancel();
    _flashController.dispose();
    // Best-effort only - dispose() is synchronous so this write is NOT
    // guaranteed to complete before teardown. The guaranteed save points are
    // Finish Set (_handleFinishSet, awaited) and the PopScope leave-guard
    // below (also awaited); this is just a backstop for whatever gap remains
    // between the last of those and the widget actually being removed.
    unawaited(_recorder.persistAll());
    super.dispose();
  }

  void _handleArmSideChanged(ArmSide side) {
    if (side == _armSide) return;
    setState(() => _armSide = side);
  }

  void _handleSample(Map<String, dynamic> data) {
    _tracker.addSample(data);
    _emgDetectorLeft.addSample(data);
    _recorder.addSample(data);
    // On-device tier-1 + tier-2 form verdict. Returns non-null only when a rep
    // just completed; drives the visual form banner, the screen-edge color
    // flash (_triggerFormFlash), AND, when the rep was bad, a physical
    // vibration-motor pulse on the sensor unit(s) (see
    // BleSensorService.pulseMotor) - distinct from LiveTrackingFeed's own
    // phone-side HapticFeedback, which fires mid-rep on entering "bad", not
    // on the completed-rep verdict this drives.
    final verdict = _formAi?.addSampleMap(data);
    if (verdict != null) {
      _lastVerdict = verdict;
      _triggerFormFlash(verdict.good);
      if (!verdict.good) {
        unawaited(context.read<BleSensorService>().pulseMotor());
      }
    }
    _lastEmgValue = (data[_emgField] as num?)?.toDouble() ?? _lastEmgValue;
    _lastJointAngle = (data[_jointAngleField] as num?)?.toDouble() ?? _lastJointAngle;

    if (mounted && _emgDetectorLeft.phase != _lastAnnouncedEmgPhase) {
      _lastAnnouncedEmgPhase = _emgDetectorLeft.phase;
      _speak(_lastAnnouncedEmgPhase == EmgActivityPhase.active ? 'Active' : 'Resting');
    }

    if (mounted) setState(() {});
  }

  /// Routes Live AI Coach speech through AccessibilityService, so it
  /// respects the same TTS on/off + speech-rate settings as the rest of the
  /// app rather than maintaining its own separate voice toggle. Guarded by
  /// the caller's own `mounted` check - this screen is the only place this
  /// voice feedback is wired up (not the pre-fatigue/readiness screen).
  void _speak(String text) {
    context.read<AccessibilityService>().speak(text);
  }

  /// Snapshot of current IMU/EMG state for the live coaching endpoint - not
  /// the full recording (see _buildPayload), just enough for a real-time cue:
  /// the latest raw readings plus the most recently completed rep's form
  /// flags (RepFormSummary, already computed client-side by _tracker).
  Map<String, dynamic> _buildAiSnapshot() {
    final formSummaries = _tracker.repFormSummaries.values.toList();
    final latestFormSummary = formSummaries.isEmpty ? null : formSummaries.last;

    // Cross-rep comparisons the dataset-driven condition engine needs but a
    // single RepFormSummary can't express on its own:
    // - "sticking point" (this rep's lift phase took far longer than recent
    //   reps - a stall mid-rep, not just a slow lift) needs recent history.
    // - "fatigue trend" (EMG engagement has dropped well below where it was
    //   earlier in the set) needs an early-session baseline to compare against.
    // Computed here (not in RepPhaseTracker) since both are about comparing
    // across reps, not measuring one.
    final priorSummaries =
        formSummaries.length > 1 ? formSummaries.sublist(0, formSummaries.length - 1) : <RepFormSummary>[];
    final recentPriorSummaries =
        priorSummaries.length > 3 ? priorSummaries.sublist(priorSummaries.length - 3) : priorSummaries;
    final recentConcentricMsAvg = recentPriorSummaries.isEmpty
        ? 0.0
        : recentPriorSummaries.map((s) => s.concentricMs).reduce((a, b) => a + b) /
            recentPriorSummaries.length;

    final earlySummaries = formSummaries.length > 2 ? formSummaries.sublist(0, 2) : formSummaries;
    final earlyEngagementRatioAvg = earlySummaries.isEmpty
        ? 0.0
        : earlySummaries.map((s) => s.engagementRatio).reduce((a, b) => a + b) / earlySummaries.length;

    return {
      'exercise_name': widget.exerciseName,
      'rep_count': _formAi?.repCount ?? 0,
      'target_reps': widget.targetReps,
      'joint_angle': _lastJointAngle,
      'extension_angle': _thresholds.extensionAngle,
      'flexion_angle': _thresholds.flexionAngle,
      'emg_envelope': _lastEmgValue,
      'emg_baseline': _emgDetectorLeft.restBaseline,
      'emg_phase': _emgDetectorLeft.phase.name,
      'imu_phase': _tracker.phase.name,
      // Live, in-progress signal: how long the rep has been stuck in its
      // current phase right now, vs. RepFormSummary's fields below which
      // only exist once a rep has actually finished one way or another.
      'current_phase_elapsed_ms': _tracker.currentPhaseElapsedMs,
      'recent_concentric_ms_avg': recentConcentricMsAvg,
      'early_engagement_ratio_avg': earlyEngagementRatioAvg,
      if (latestFormSummary != null) ...latestFormSummary.toJson().map(
            (key, value) => MapEntry('last_rep_$key', value),
          ),
    };
  }

  /// Fetches one live coaching cue and updates the card - skips while a
  /// request is already in flight (a slow/offline backend call shouldn't
  /// pile up retries every _aiInsightInterval) and before any rep has
  /// completed (nothing meaningful to comment on yet).
  Future<void> _fetchLiveCoachInsight() async {
    if (_isFetchingInsight || !mounted) return;
    if ((_formAi?.repCount ?? 0) == 0) return;

    setState(() => _isFetchingInsight = true);
    final aiService = context.read<AiService>();
    final insight = await aiService.fetchLiveCoachingInsight(_buildAiSnapshot());

    if (!mounted) return;
    final newMessage = insight['message'] as String?;
    final newSeverity = insight['severity'] as String?;
    // Only speak when the cue actually changed - otherwise "Form looks
    // solid" (or any unchanged warning) would repeat every
    // _aiInsightInterval for as long as nothing new happens, which is more
    // annoying than helpful for something meant to run throughout a set.
    final messageChanged = newMessage != null && newMessage != _liveCoachMessage;
    setState(() {
      _isFetchingInsight = false;
      _liveCoachMessage = newMessage ?? _liveCoachMessage;
      _liveCoachSeverity = newSeverity ?? _liveCoachSeverity;
    });

    if (messageChanged) {
      _speak('${_verdictPrefixFor(_liveCoachSeverity)} $newMessage');
    }
  }

  /// Spoken-only verdict prefix announcing whether the cue means form was
  /// correct or not, before the recommendation sentence itself - the card's
  /// on-screen text stays just the plain phrase (icon/color already carry
  /// that distinction visually there).
  String _verdictPrefixFor(String severity) => switch (severity) {
        'critical' => 'Critical form issue.',
        'warning' => 'Form correction needed.',
        _ => 'Good form.',
      };

  @override
  Widget build(BuildContext context) {
    final isDarkMode = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isDarkMode ? const Color(0xFF121212) : AppColorsEnhanced.offWhite;
    final cardColor = isDarkMode ? const Color(0xFF1E1E1E) : Colors.white;
    final textColor = isDarkMode ? Colors.white : AppColorsEnhanced.darkText;
    final targetReached = (_formAi?.repCount ?? 0) >= widget.targetReps;

    return PopScope(
      // Blocks the immediate pop (back button, AppBar back arrow, or any
      // Navigator.pop while this route is on top) so the dataset flush below
      // can actually be awaited before the screen tears down - dispose()
      // can't await anything, so it can't be the guaranteed save point.
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        await _recorder.persistAll();
        if (mounted) Navigator.of(context).pop(result);
      },
      child: Stack(
        children: [
          _buildScaffold(bgColor, cardColor, textColor, targetReached),
          _buildFormFlashOverlay(),
        ],
      ),
    );
  }

  /// Full-screen border glow that flashes on each rep verdict (see
  /// _triggerFormFlash) and fades out over _flashController's duration - a
  /// peripheral-vision cue layered on top of everything else (banner, limb
  /// indicator colors, haptics) rather than replacing them. IgnorePointer so
  /// it never intercepts taps, and it's fully transparent/inert until the
  /// first verdict lands (controller starts at 0 = opacity 0).
  Widget _buildFormFlashOverlay() {
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _flashController,
        builder: (context, child) {
          return Positioned.fill(
            child: Opacity(
              opacity: (1.0 - _flashController.value).clamp(0.0, 1.0),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(color: _flashColor, width: 10),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildScaffold(Color bgColor, Color cardColor, Color textColor, bool targetReached) {
    return Scaffold(
      backgroundColor: bgColor,
      appBar: AppBar(
        backgroundColor: bgColor,
        elevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: textColor),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          widget.exerciseName,
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: textColor),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The top rep-counter card was removed - the rep count now
              // lives solely under each limb figure in the live feed below
              // (LimbStateIndicator's "Rep N"), fed the same form-check count.
              LiveTrackingFeed(
                isRecording: true,
                onSample: _handleSample,
                thresholds: _thresholds,
                armSide: _armSideSelectable ? _armSide : null,
                leftRepCount: _formAi?.repCount ?? 0,
                rightRepCount: _formAi?.repCount ?? 0,
              ),
              const SizedBox(height: 16),
              if (_lastVerdict != null) ...[
                _buildFormVerdictBanner(),
                const SizedBox(height: 16),
              ],
              // "Flag last rep" and the Set Recording card (segmented-reps
              // export, View JSON, Save) were developer/debugging tools, not
              // user-facing features - removed from this screen. The arm
              // side selector they used to live inside is kept (still a
              // real user-facing control), just moved into its own small card.
              if (_armSideSelectable) ...[
                _buildArmSideCard(cardColor, textColor),
                const SizedBox(height: 24),
              ],
              _buildLiveCoachCard(cardColor, textColor),
              const SizedBox(height: 32),
              FilledButton(
                onPressed: () => _handleFinishSet(context),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  backgroundColor: AppColorsEnhanced.primaryRed,
                ),
                child: Text(
                  targetReached ? 'TARGET REACHED · FINISH SET' : 'FINISH SET',
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, letterSpacing: 0.5),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Per-rep form verdict banner. Green when the last completed rep passed
  /// both tiers, red with the corrective message when tier-1 (ROM) or tier-2
  /// (RF) flagged it. The hardware motor pulse for a bad verdict is fired
  /// from _handleSample (as soon as the verdict lands), not from here - this
  /// is purely the visual "banner" surface, rebuilt on the next setState.
  Widget _buildFormVerdictBanner() {
    final v = _lastVerdict;
    if (v == null) return const SizedBox.shrink();
    final good = v.good;
    final color =
        good ? AppColorsEnhanced.successGreen : AppColorsEnhanced.errorRed;
    final bodyColor = Theme.of(context).brightness == Brightness.dark
        ? Colors.white70
        : AppColorsEnhanced.darkText;
    final source = switch (v.source) {
      FormVerdictSource.tier2 =>
        'AI check · ${((v.probability ?? 0) * 100).round()}% confident',
      FormVerdictSource.tier1 => 'Range-of-motion rule',
      FormVerdictSource.good => 'Form OK',
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color, width: 1.5),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            good ? Icons.check_circle_rounded : Icons.error_outline_rounded,
            color: color,
            size: 26,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Rep ${v.repNumber} · ${good ? 'Good form' : 'Form check'}',
                  style: TextStyle(
                      fontWeight: FontWeight.w700, color: color, fontSize: 15),
                ),
                const SizedBox(height: 3),
                Text(
                  v.message,
                  style: TextStyle(fontSize: 13.5, height: 1.25, color: bodyColor),
                ),
                const SizedBox(height: 4),
                Text(
                  source,
                  style: TextStyle(
                    fontSize: 11,
                    color: color.withValues(alpha: 0.9),
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.3,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Hands off to the finish-set screen with this set's live results
  /// (current rep count, which set number this is) so it can display the
  /// actual performance instead of asking the user to type it back in.
  /// Stays on this same ActiveWorkoutScreen instance (pushNamed, not
  /// pushReplacement) so a 'next_set' result can reset the rep detectors in
  /// place rather than rebuilding a fresh screen.
  Future<void> _handleFinishSet(BuildContext context) async {
    // Guaranteed save point (item 5): don't rely on the person remembering to
    // tap "Export CSV", or on dispose()'s best-effort/unawaited flush - a
    // finished set always has a sealed, on-disk CSV artifact even if nothing
    // else is ever tapped. Safe to call again on a later set/finish (appends).
    await _recorder.finishAndExport();
    if (!mounted) return;

    final result = await Navigator.of(context).pushNamed(
      '/finish-set',
      arguments: {
        'exerciseName': widget.exerciseName,
        'targetSets': widget.targetSets,
        'targetReps': widget.targetReps,
        'targetWeight': widget.targetWeight,
        'actualReps': _formAi?.repCount ?? 0,
        'currentSet': _currentSet,
        'sessionId': widget.sessionId,
        'setId': widget.setId,
      },
    );

    if (result == 'next_set' && mounted) {
      setState(() {
        _emgDetectorLeft.reset();
        _tracker.reset();
        // New set: reset the form engine so rep 1 of this set is treated as
        // rep 1 again (tier-2 skipped on the set's first rep).
        _formAi?.resetForNewSet();
        _lastVerdict = null;
        _currentSet++;
      });
    }
  }

  /// Small card holding just the arm-side selector - the Set Recording card
  /// it used to live inside (segmented-reps text, View JSON, Save) was
  /// developer/debugging-only and got removed from this screen; the selector
  /// itself is still a real user-facing control (which arm the live feed and
  /// export data get labeled as), so it keeps its own minimal home.
  Widget _buildArmSideCard(Color cardColor, Color textColor) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColorsEnhanced.borderGrey, width: 1),
      ),
      child: _buildArmSideSelector(textColor),
    );
  }

  /// Lets the user say which arm the single connected band is actually
  /// strapped to right now, so the live feed and JSON export label it
  /// correctly instead of always saying "Left Arm" (the bug this fixes) -
  /// needed for unilateral testing with one working arm-band pair. This is
  /// a label only, not a channel switch, so changing it doesn't reset the
  /// in-progress rep count.
  Widget _buildArmSideSelector(Color textColor) {
    return Row(
      children: [
        Text(
          'Arm:',
          style: TextStyle(fontSize: 12, color: textColor.withValues(alpha: 0.6), fontWeight: FontWeight.w600),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: SegmentedButton<ArmSide>(
            segments: const [
              ButtonSegment(value: ArmSide.left, label: Text('Left')),
              ButtonSegment(value: ArmSide.right, label: Text('Right')),
              ButtonSegment(value: ArmSide.both, label: Text('Both')),
            ],
            selected: {_armSide},
            onSelectionChanged: (selection) => _handleArmSideChanged(selection.first),
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
          ),
        ),
      ],
    );
  }

  /// Live AI Coach card - replaces the old "AI Recommendation / COMING
  /// SOON" placeholder. Shows the latest cue from _fetchLiveCoachInsight,
  /// styled by _liveCoachSeverity, with a small pulsing dot indicating the
  /// AI is actively monitoring (rather than the card being static/
  /// disabled). The card itself never disappears once a recording starts -
  /// only its body content changes - so its presence alone doesn't depend
  /// on backend availability. New cues are also spoken aloud (see _speak
  /// in _fetchLiveCoachInsight), along with active/resting phase
  /// announcements from _handleSample.
  Widget _buildLiveCoachCard(Color cardColor, Color textColor) {
    final message = _liveCoachMessage;
    // Three severities, matching the Real-Time Exercise Feedback Dataset's
    // own Good/Warning/Critical legend: green positive reinforcement, amber
    // minor correction, red stop/reset instruction.
    final (IconData severityIcon, Color accentColor) = switch (_liveCoachSeverity) {
      'critical' => (Icons.dangerous_outlined, AppColorsEnhanced.errorRed),
      'warning' => (Icons.warning_amber_rounded, AppColorsEnhanced.accentOrange),
      _ => (Icons.check_circle_outline, AppColorsEnhanced.successGreen),
    };
    final displayColor = message == null ? textColor.withValues(alpha: 0.5) : accentColor;
    final isCritical = _liveCoachSeverity == 'critical';

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColorsEnhanced.borderGrey, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome, size: 18, color: textColor.withValues(alpha: 0.5)),
              const SizedBox(width: 8),
              Text(
                'Live AI Coach',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: textColor),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: textColor.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const _PulsingMonitorDot(),
                    const SizedBox(width: 6),
                    Text(
                      'MONITORING',
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: textColor.withValues(alpha: 0.5)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (message == null)
            Text(
              'Complete a rep to get real-time form and fatigue feedback here.',
              style: TextStyle(fontSize: 13, color: textColor.withValues(alpha: 0.6)),
            )
          else
            Container(
              padding: isCritical ? const EdgeInsets.all(10) : EdgeInsets.zero,
              decoration: isCritical
                  ? BoxDecoration(
                      color: AppColorsEnhanced.errorRed.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: AppColorsEnhanced.errorRed.withValues(alpha: 0.3)),
                    )
                  : null,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(severityIcon, size: 18, color: displayColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      message,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: isCritical ? FontWeight.w600 : FontWeight.normal,
                        color: isCritical ? displayColor : textColor.withValues(alpha: 0.85),
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (_isFetchingInsight) ...[
            const SizedBox(height: 10),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.5, color: textColor.withValues(alpha: 0.4)),
                ),
                const SizedBox(width: 8),
                Text(
                  'Checking your form...',
                  style: TextStyle(fontSize: 11, color: textColor.withValues(alpha: 0.4)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Small pulsing dot signaling "the AI is actively watching your sensor
/// data right now" - decorative only, self-contained so it doesn't pull the
/// parent screen's State into managing an AnimationController for it.
class _PulsingMonitorDot extends StatefulWidget {
  const _PulsingMonitorDot();

  @override
  State<_PulsingMonitorDot> createState() => _PulsingMonitorDotState();
}

class _PulsingMonitorDotState extends State<_PulsingMonitorDot> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween<double>(begin: 0.3, end: 1.0).animate(
        CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
      ),
      child: Container(
        width: 8,
        height: 8,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          color: AppColorsEnhanced.successGreen,
        ),
      ),
    );
  }
}
