import 'dart:io';

import 'package:flutter/painting.dart' as painting show applyBoxFit;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kurage/cache/cover_cache.dart';
import 'package:kurage/widgets/rounded_image_with_shadow.dart';

enum ReaderOpeningState { preparing, loadingPage, ready }

/// The card to land on when returning from another volume in the same
/// reading session. A null rect means the active volume is hidden by a
/// Library filter, so the reader simply fades away instead of targeting a
/// different volume's card.
class CoverReturnTarget {
  const CoverReturnTarget({required this.coverPath, required this.rect});

  final String coverPath;
  final Rect? rect;
}

/// Animates a tapped cover into the center of the destination screen.
/// [pageReady] is optional: readers can keep the cover onscreen until the
/// first page is decoded. The route owns and disposes the notifiers.
class CoverOpeningRoute<T> extends PageRouteBuilder<T> {
  CoverOpeningRoute({
    required WidgetBuilder builder,
    required Rect sourceRect,
    required String coverPath,
    ValueNotifier<bool>? pageReady,
    ValueNotifier<ReaderOpeningState>? openingState,
    // Set by the reader before popping: page index zero needs no cover fade.
    ValueNotifier<bool>? skipReturnFade,
    ValueNotifier<CoverReturnTarget?>? returnTarget,
  }) : pageReady = pageReady,
       openingState = openingState,
       skipReturnFade = skipReturnFade,
       returnTarget = returnTarget,
       super(
         transitionDuration: const Duration(milliseconds: 300),
         // For other pages: keep the 200ms fade, then shrink for 300ms.
         // Page zero skips the fade and shrinks for 300ms.
         reverseTransitionDuration: pageReady == null
             ? Duration.zero
             : const Duration(milliseconds: 500),
         // The collection underneath must remain painted during the return
         // animation; otherwise shrinking the reader reveals a black screen.
         opaque: pageReady == null,
         pageBuilder: (context, animation, secondaryAnimation) =>
             builder(context),
         transitionsBuilder: (context, animation, secondaryAnimation, child) =>
             _CoverOpeningTransition(
               animation: animation,
               sourceRect: sourceRect,
               coverPath: coverPath,
               pageReady: pageReady,
               openingState: openingState,
               skipReturnFade: skipReturnFade,
               returnTarget: returnTarget,
               child: child,
             ),
       );

  final ValueNotifier<bool>? pageReady;
  final ValueNotifier<ReaderOpeningState>? openingState;
  final ValueNotifier<bool>? skipReturnFade;
  final ValueNotifier<CoverReturnTarget?>? returnTarget;

  @override
  bool didPop(T? result) {
    // Choose the reverse duration at pop time, once the reader has identified
    // its current page. The route's controller is created on push, before
    // skipReturnFade has a meaningful value.
    if (pageReady != null) {
      controller?.reverseDuration =
          returnTarget?.value?.rect == null && returnTarget?.value != null
          ? const Duration(milliseconds: 180)
          : (skipReturnFade?.value ?? false)
          ? const Duration(milliseconds: 300)
          : const Duration(milliseconds: 500);
    }
    return super.didPop(result);
  }

  @override
  void dispose() {
    returnTarget?.dispose();
    skipReturnFade?.dispose();
    openingState?.dispose();
    pageReady?.dispose();
    super.dispose();
  }
}

class _CoverOpeningTransition extends StatelessWidget {
  const _CoverOpeningTransition({
    required this.animation,
    required this.sourceRect,
    required this.coverPath,
    required this.pageReady,
    required this.openingState,
    required this.skipReturnFade,
    required this.returnTarget,
    required this.child,
  });

  final Animation<double> animation;
  final Rect sourceRect;
  final String coverPath;
  final ValueNotifier<bool>? pageReady;
  final ValueNotifier<ReaderOpeningState>? openingState;
  final ValueNotifier<bool>? skipReturnFade;
  final ValueNotifier<CoverReturnTarget?>? returnTarget;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        animation,
        ?pageReady,
        ?openingState,
        ?skipReturnFade,
        ?returnTarget,
      ]),
      child: child,
      builder: (context, destination) {
        final size = MediaQuery.sizeOf(context);
        // The reader paints full-screen Image.file(..., fit: BoxFit.contain).
        // Animate the cover into that *same* viewport and use BoxFit.contain
        // for its final image, rather than guessing its intrinsic aspect ratio.
        // The grid's 0.64 aspect ratio is a crop, not the page's dimensions.
        final Rect target;
        if (pageReady != null) {
          target = Offset.zero & size;
        } else {
          const coverAspectRatio = 0.64;
          final width = (size.width * 0.78).clamp(1.0, 360.0).toDouble();
          final height = (width / coverAspectRatio)
              .clamp(1.0, size.height * 0.72)
              .toDouble();
          target = Rect.fromCenter(
            center: Offset(size.width / 2, size.height / 2),
            width: height * coverAspectRatio,
            height: height,
          );
        }
        final progress = Curves.easeOutCubic.transform(
          animation.value.clamp(0.0, 1.0).toDouble(),
        );
        // If measuring a source cover fails, animate from the center.
        final begin = sourceRect.isEmpty ? target : sourceRect;
        final rect = Rect.lerp(begin, target, progress)!;
        final arrived = animation.status == AnimationStatus.completed;
        final ready = pageReady?.value ?? true;

        if (pageReady != null && animation.status == AnimationStatus.reverse) {
          final landing = returnTarget?.value;
          // Filtered Collections may not contain the current volume's card.
          // Fade to the Collection rather than shrink to an unrelated card.
          if (landing != null && landing.rect == null) {
            return Opacity(opacity: animation.value, child: destination!);
          }
          final returnRect = landing?.rect ?? begin;
          final returnCoverPath = landing?.coverPath ?? coverPath;
          // On Back, first replace the current reader page with the cover.
          // Only after that fade completes do we move the cover to its card.
          final elapsed = 1.0 - animation.value.clamp(0.0, 1.0);
          final onCoverPage = skipReturnFade?.value ?? false;
          // On page zero, shrink immediately over 300ms. On other pages,
          // keep the 200ms fade, then shrink over the final 300ms.
          final coverFade = onCoverPage
              ? 1.0
              : Curves.easeOut.transform(
                  (elapsed * 2.5).clamp(0.0, 1.0).toDouble(),
                );
          final shrink = Curves.easeInOutCubic.transform(
            onCoverPage
                ? elapsed.clamp(0.0, 1.0).toDouble()
                : ((elapsed - 0.4) / 0.6).clamp(0.0, 1.0).toDouble(),
          );
          final returningRect = Rect.lerp(target, returnRect, shrink)!;

          // A card's grid thumbnail may be cropped, while the reader cover
          // uses BoxFit.contain. Fade out the moving cover just as it reaches
          // the original card so those differing fits cannot visibly snap.
          final landingFade =
              1.0 - ((shrink - 0.88) / 0.12).clamp(0.0, 1.0).toDouble();

          return Stack(
            fit: StackFit.expand,
            children: [
              // The route is non-opaque so the Collection can be revealed as
              // the cover shrinks. Keep it completely hidden while the reader
              // fades to black; otherwise the grid flashes through mid-fade.
              ColoredBox(color: Colors.black.withValues(alpha: 1.0 - shrink)),
              Opacity(opacity: 1.0 - coverFade, child: destination!),
              IgnorePointer(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned.fromRect(
                      rect: returningRect,
                      child: Opacity(
                        opacity: coverFade * landingFade,
                        child: _ReaderOpeningCover(
                          coverPath: returnCoverPath,
                          radius:
                              10 *
                              const Interval(
                                0.0,
                                0.88,
                                curve: Curves.easeOutCubic,
                              ).transform(shrink),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        }

        return Stack(
          fit: StackFit.expand,
          children: [
            destination!,
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: arrived && ready ? 0 : 1,
                duration: const Duration(milliseconds: 140),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(color: Colors.black.withValues(alpha: 0.90)),
                    Positioned.fromRect(
                      rect: rect,
                      child: pageReady == null
                          ? RoundedImageWithShadow(
                              imageUrl: coverPath,
                              radius: 10,
                              shadowColor: Colors.transparent,
                            )
                          : _ReaderOpeningCover(
                              coverPath: coverPath,
                              radius:
                                  10 *
                                  (1 -
                                      const Interval(
                                        0.3,
                                        1.0,
                                        curve: Curves.easeInOutCubic,
                                      ).transform(animation.value)),
                            ),
                    ),
                    if (arrived &&
                        !ready &&
                        (openingState?.value ??
                                ReaderOpeningState.loadingPage) ==
                            ReaderOpeningState.loadingPage)
                      Positioned(
                        bottom: MediaQuery.paddingOf(context).bottom + 24,
                        left: 0,
                        right: 0,
                        child: const Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Display the uncropped cover in exactly the same viewport and fit mode
/// used by the reader. Grid thumbnails are intentionally cropped to 0.64.
class _ReaderOpeningCover extends StatelessWidget {
  const _ReaderOpeningCover({required this.coverPath, required this.radius});

  final String coverPath;
  final double radius;

  Widget _clipFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    // Native Image supplies its decoded RawImage to the frame builder.
    // Reuse its dimensions without resolving another image stream.
    if (radius <= 0 || child is! RawImage) return child;
    final image = child.image;
    if (image == null) return child;

    return ClipRRect(
      clipper: _FittedCoverClipper(
        imageSize: Size(image.width.toDouble(), image.height.toDouble()),
        radius: radius,
      ),
      child: child,
    );
  }

  Widget _fallback() => Image.asset(
    'assets/images/NoCoverArt.png',
    fit: BoxFit.contain,
    excludeFromSemantics: true,
    frameBuilder: _clipFrame,
  );

  @override
  Widget build(BuildContext context) {
    if (coverPath.isEmpty || coverPath.toLowerCase() == 'asset') {
      return _fallback();
    }

    if (coverPath.startsWith('http://') || coverPath.startsWith('https://')) {
      return Image(
        image: CachedNetworkImageProvider(
          coverUrl(coverPath),
          cacheManager: CoverCacheManager.instance,
        ),
        fit: BoxFit.contain,
        filterQuality: FilterQuality.low,
        excludeFromSemantics: true,
        frameBuilder: _clipFrame,
        errorBuilder: (context, error, stackTrace) => _fallback(),
      );
    }

    return Image.file(
      File(coverPath),
      fit: BoxFit.contain,
      excludeFromSemantics: true,
      frameBuilder: _clipFrame,
    );
  }
}

/// Match the centered destination rectangle used by BoxFit.contain.
/// The surrounding layout may include letterboxing or pillarboxing.
class _FittedCoverClipper extends CustomClipper<RRect> {
  const _FittedCoverClipper({required this.imageSize, required this.radius});

  final Size imageSize;
  final double radius;

  @override
  RRect getClip(Size size) {
    final fitted = painting.applyBoxFit(BoxFit.contain, imageSize, size);

    final rect = Alignment.center.inscribe(
      fitted.destination,
      Offset.zero & size,
    );

    return RRect.fromRectAndRadius(rect, Radius.circular(radius));
  }

  @override
  bool shouldReclip(_FittedCoverClipper oldClipper) =>
      oldClipper.imageSize != imageSize || oldClipper.radius != radius;
}
