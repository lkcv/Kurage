import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

class CollectionPageRoute<T> extends PageRouteBuilder<T> {
  CollectionPageRoute({required WidgetBuilder builder})
    : super(
        pageBuilder: (context, animation, secondaryAnimation) =>
            builder(context),
        transitionDuration: const Duration(milliseconds: 280),
        reverseTransitionDuration: const Duration(milliseconds: 240),
      );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final progress = animation.drive(
      CurveTween(curve: Curves.easeOutCubic),
    );

    final transition = FadeTransition(
      opacity: progress,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0.018, 0),
          end: Offset.zero,
        ).animate(progress),
        child: child,
      ),
    );

    return Theme.of(context).platform == TargetPlatform.android
        ? _PredictiveBack(route: this, child: transition)
        : transition;
  }
}

class _PredictiveBack extends StatefulWidget {
  const _PredictiveBack({
    required this.route,
    required this.child,
  });

  final PageRoute<dynamic> route;
  final Widget child;

  @override
  State<_PredictiveBack> createState() => _PredictiveBackState();
}

class _PredictiveBackState extends State<_PredictiveBack>
    with WidgetsBindingObserver {
  double _initialProgress = 1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent event) {
    final route = widget.route;
    if (event.isButtonEvent ||
        !route.isCurrent ||
        route.popGestureInProgress) {
      return false;
    }

    final animation = route.animation!;

    // Relax only the entrance animation restriction.
    // Preserve PopScope and nested Navigator protection.
    final entering =
        animation.status == AnimationStatus.forward &&
        !route.isFirst &&
        !route.willHandlePopInternally &&
        route.popDisposition == RoutePopDisposition.pop;

    if (!route.popGestureEnabled && !entering) return false;

    _initialProgress = animation.value;

    route.handleStartBackGesture(
      progress: _initialProgress * (1 - event.progress),
    );
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent event) =>
      widget.route.handleUpdateBackGestureProgress(
        progress: _initialProgress * (1 - event.progress),
      );

  @override
  void handleCancelBackGesture() =>
      widget.route.handleCancelBackGesture();

  @override
  void handleCommitBackGesture() {
    final route = widget.route;
    final navigator = route.navigator;
    if (navigator == null) return;

    if (!route.isCurrent ||
        route.willHandlePopInternally ||
        route.popDisposition != RoutePopDisposition.pop) {
      route.handleCancelBackGesture();
      return;
    }

    // Flutter #184653: reverse from the controller's current value
    // instead of resetting it to 1 before completing the pop.
    navigator.pop();

    if (route.isCurrent) {
      route.handleCancelBackGesture();
      return;
    }

    unawaited(
      route.completed.then<void>((_) {
        if (navigator.mounted) navigator.didStopUserGesture();
      }),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
