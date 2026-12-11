import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/scheduler.dart';

/// Temporary opt-in probe for the native Wayland Vulkan benchmark.
/// The engine delivers timing batches asynchronously; never request frames here.
void installSonyFrameTimingProbe() {
  if (!Platform.isLinux ||
      Platform.environment['SONY_FLUTTER_FRAME_TIMING'] != '1') {
    return;
  }
  SchedulerBinding.instance.addTimingsCallback(_reportTimings);
}

void _reportTimings(List<FrameTiming> timings) {
  // Keep the engine's integer microseconds intact. Do not use DateTime or the
  // arrival time of this callback as a frame timestamp.
  final rows = [
    for (final timing in timings)
      [
        timing.frameNumber,
        timing.timestampInMicroseconds(FramePhase.vsyncStart),
        timing.timestampInMicroseconds(FramePhase.buildStart),
        timing.timestampInMicroseconds(FramePhase.buildFinish),
        timing.timestampInMicroseconds(FramePhase.rasterStart),
        timing.timestampInMicroseconds(FramePhase.rasterFinish),
      ],
  ];
  // One log record per engine batch, not a synchronous file write per frame.
  // ignore: avoid_print
  print('SONY_FRAME_TIMINGS_V1 ${jsonEncode(rows)}');
}
