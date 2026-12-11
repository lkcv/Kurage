import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:kurage/providers/update_pagenum.dart';
import 'package:kurage/providers/download_queue.dart';
import 'package:isar_community/isar.dart';
import 'package:kurage/models/entry.dart';
import 'package:kurage/variables.dart';
import 'package:kurage/providers/app_settings_store.dart';
import 'package:kurage/providers/session_store.dart';
import 'package:flutter/services.dart';
import 'package:auto_size_text/auto_size_text.dart';
import 'dart:collection';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';
import 'package:kurage/providers/connection_manager.dart';
import 'package:kurage/providers/error_classification.dart';
import 'package:kurage/providers/cbz_stream.dart';
import 'package:kurage/cache/reader_page_cache.dart';
import 'package:kurage/cache/reader_prefilter_cache.dart';
import 'package:kurage/cache/cover_cache.dart';
import 'package:kurage/widgets/reader_pinch_zoom.dart';
import 'package:kurage/widgets/reader_page_image.dart';
import 'package:kurage/widgets/cover_opening_route.dart';
import 'package:kurage/widgets/linux_gamepad_input.dart';

// Keep the native Android stretch armed through insignificant scroll updates
// while a boundary swipe is waiting for release.
class _ReaderScrollBehavior extends MaterialScrollBehavior {
  const _ReaderScrollBehavior(this.isVolumeSwipeArmed);

  final bool Function() isVolumeSwipeArmed;

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (getPlatform(context) != TargetPlatform.android ||
        !Theme.of(context).useMaterial3) {
      return super.buildOverscrollIndicator(context, child, details);
    }

    return StretchingOverscrollIndicator(
      axisDirection: details.direction,
      clipBehavior: details.decorationClipBehavior ?? Clip.hardEdge,
      notificationPredicate: (notification) =>
          notification.depth == 0 &&
          !(isVolumeSwipeArmed() && notification is ScrollUpdateNotification),
      child: child,
    );
  }
}

/// Explicit destination for desktop volume-boundary navigation.
enum AdjacentVolumeStart { first, last }

// Keep recovery budgets per page, not per reader session. A new successful
// load or an explicit retry starts a fresh failure episode.
class _PageLoadFailure {
  _PageLoadFailure(
    this.error, {
    required this.foregroundAttempted,
    required this.prefetchRetried,
    required this.reconnectRetried,
  }) : failedAt = DateTime.now();

  final Object error;
  final DateTime failedAt;
  final bool foregroundAttempted;
  final bool prefetchRetried;
  final bool reconnectRetried;

  bool get retryable => isRetryableTransferError(error);
}

class CbzReader extends StatefulWidget {
  final String title;
  final String comicId;

  /// Signal the cover transition once the first page is decoded and painted.
  final ValueNotifier<bool>? openingReady;
  final ValueNotifier<ReaderOpeningState>? openingState;

  /// Shared with the opening route to skip the reverse fade on page zero.
  final ValueNotifier<bool>? skipReturnFade;

  /// Available only when reading directly from an ordered Collection session.
  final String? nextVolumeTitle;
  final String? nextVolumeCover;
  final Future<String?> Function(bool fromDesktop)? onNextVolume;
  final String? previousVolumeTitle;
  final String? previousVolumeCover;
  final Future<String?> Function(bool fromDesktop)? onPreviousVolume;
  final AdjacentVolumeStart? adjacentVolumeStart;

  /// Prepare the active volume's cover position before popping this route.
  final Future<void> Function()? onPrepareCoverReturn;
  final bool continuingVolume;
  final VoidCallback? onContinuationLoadFailed;
  final bool stagedContinuation;
  final VoidCallback? onContinuationReady;
  final VoidCallback? onExitStarted;

  const CbzReader({
    super.key,
    required this.title,
    required this.comicId,
    this.openingReady,
    this.openingState,
    this.skipReturnFade,
    this.nextVolumeTitle,
    this.nextVolumeCover,
    this.onNextVolume,
    this.previousVolumeTitle,
    this.previousVolumeCover,
    this.onPreviousVolume,
    this.adjacentVolumeStart,
    this.onPrepareCoverReturn,
    this.continuingVolume = false,
    this.onContinuationLoadFailed,
    this.stagedContinuation = false,
    this.onContinuationReady,
    this.onExitStarted,
  });

  @override
  State<CbzReader> createState() => _CbzReaderState();
}

class _CbzReaderState extends State<CbzReader>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late String title;
  late String comicId;
  int pageNum = 0;
  int pageNums = 0;
  double progress = 0.0;
  late String path;
  late List<String> pages = [];
  late String direction;
  bool _loading = true;
  bool _continuationFrameScheduled = false;
  bool _showOverlay = false;
  bool _overlayPinned = false;
  // A replacement reader must receive a fresh key down before accepting repeats.
  final Set<PhysicalKeyboardKey> _readerPageKeys = {};
  bool _exiting = false;
  bool _appResumed = true;
  int _currentPage = 0;
  int? _pendingLocalPage;
  bool _savingLocalProgress = false;
  PageController? _pageController;
  final ScrollController _verticalScrollController = ScrollController();
  bool _zoomScrollLocked = false;
  // Track touches above PageView: once a drag starts, the next pointer may
  // hit a neighboring page, not the first page's ReaderPinchZoom.
  final Map<int, Offset> _readerTouches = <int, Offset>{};
  VelocityTracker? _panVelocityTracker;
  final Map<int, GlobalKey<ReaderPinchZoomState>> _zoomPageKeys = {};
  final Map<int, ValueNotifier<double>> _zoomScales = {};
  final ReaderPrefilterCache _prefilter = ReaderPrefilterCache();
  bool _prefilterHasNavigated = false;
  int _prefilterStep = 1;
  int? _tapLegTarget;
  bool _pagerScrolling = false;
  final Map<int, GlobalKey> _verticalPageKeys = {};
  int? _firstTouchPage;
  int? _activeZoomPage;
  bool _gestureHadMultitouch = false;
  // Only a new swipe starting at the first/last page boundary may switch
  // volumes. 1 means next, -1 means previous; zero means no armed gesture.
  // Pointer observation leaves PageView, vertical scrolling and zoom intact.
  bool _canSwipeNext = false;
  bool _canSwipePrevious = false;
  int _volumeSwipeDelta = 0;
  bool _volumeSwipePending = false;
  String? _volumeSwipeMessage;
  Timer? _volumeSwipeMessageTimer;
  Timer? _mouseOverlayTimer;
  Offset? _volumeSwipeOrigin;
  double _volumeSwipeReversal = 0;
  // A zoomed page owns the first drag. Only a fresh swipe that STARTS at an
  // image boundary is allowed to turn exactly one page.
  Offset? _singleFingerStart;
  bool _edgePositiveAtStart = false;
  bool _edgeNegativeAtStart = false;
  bool _edgeTurnConsumed = false;
  bool _edgePageTurnPending = false;
  static const _normalDuration = Duration(milliseconds: 300);
  static const _fastDuration = Duration(milliseconds: 80);

  late final Ticker _tapTicker = createTicker(_onTapTick);
  final Queue<int> _tapQueue = Queue<int>();
  Duration _lastTick = Duration.zero;
  double _from = 0, _to = 0, _t = 0;
  Curve _legCurve = Curves.easeOutCubic;
  int _lastTarget = 0;
  double _wheelDelta = 0;
  DateTime? _lastWheelEvent;
  DateTime? _lastWheelTurn;

  // Streaming support
  bool _isStreaming = false;
  CbzStream? _stream;
  Session? _streamSession;
  final Map<int, File> _pageCache = {};
  final Map<int, Future<File>> _pageLoads = {};
  final Map<int, _PageLoadFailure> _failedPageLoads = {};
  static const _prefetchRetryCooldown = Duration(seconds: 1);
  late final ConnectionManager _connectionManager;
  bool _observedOffline = false;
  final Map<int, String> _chapterLabels = {};
  Future<void>? _streamInitialization;
  // The previous reader instance may still be copying pages when reopened.
  // Its cleanup must finish before a new CbzStream uses the same temp path.
  static final Map<String, Future<void>> _cleanupByVolume = {};

  late final Future<void> _initialLoad;
  Future<Entry?>? _observedDownload;
  bool _switchingToLocal = false;

  @override
  void initState() {
    super.initState();
    if (Platform.isLinux) {
      LinuxGamepadInput.instance.addListener(_onGamepad);
      FocusManager.instance.addEarlyKeyEventHandler(_onReaderKey);
    }
    WidgetsBinding.instance.addObserver(this);
    title = widget.title;
    comicId = widget.comicId;
    _connectionManager = context.read<ConnectionManager>();
    _observedOffline = _connectionManager.status == ConnectionStatus.offline;
    _connectionManager.addListener(_onConnectionChanged);
    _initialLoad = _load();
    DownloadQueue.instance.addListener(_onDownloadQueueChanged);
    _onDownloadQueueChanged();
  }

  @override
  void didUpdateWidget(covariant CbzReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.stagedContinuation && !widget.stagedContinuation) {
      _updatePrefilterPause();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (!_appResumed) {
      _updatePrefilterPause();
      return;
    }

    // Restore decoded neighbors after the first resumed frame, without
    // discarding images that survived in either cache.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_appResumed) return;
      if (!_loading &&
          !_exiting &&
          !_volumeSwipePending &&
          !widget.stagedContinuation &&
          pageNums > 0) {
        _precacheAround(_currentPage);
        _prefilter.retryMissing();
      }
      _updatePrefilterPause();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    if (Platform.isLinux) {
      FocusManager.instance.removeEarlyKeyEventHandler(_onReaderKey);
      LinuxGamepadInput.instance.removeListener(_onGamepad);
    }
    WidgetsBinding.instance.removeObserver(this);
    _connectionManager.removeListener(_onConnectionChanged);
    DownloadQueue.instance.removeListener(_onDownloadQueueChanged);
    _volumeSwipeMessageTimer?.cancel();
    _mouseOverlayTimer?.cancel();
    _pageController?.dispose();
    _verticalScrollController.dispose();
    _prefilter.dispose();
    for (final scale in _zoomScales.values) {
      scale.dispose();
    }
    _tapTicker.dispose();
    _clearStreamAfterPageWork(_stream);
    super.dispose();
  }

  Widget _buildDownloadButton(ColorScheme scheme) {
    final manager = DownloadQueue.instance;
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        DownloadJob? job;
        for (final candidate in manager.jobs) {
          if (candidate.id == comicId) {
            job = candidate;
            break;
          }
        }
        final active =
            _switchingToLocal ||
            (job != null &&
                (job.state == DownloadJobState.queued ||
                    job.state == DownloadJobState.downloading ||
                    job.state == DownloadJobState.waitingForNetwork ||
                    job.state == DownloadJobState.waitingForServer ||
                    job.state == DownloadJobState.canceling));
        final offline =
            Provider.of<ConnectionManager>(context).status ==
            ConnectionStatus.offline;
        final enabled = !active && !offline;
        final progress = _switchingToLocal ? 100.0 : (job?.progress ?? 0.0);

        return GestureDetector(
          onTap: enabled ? _downloadInBackground : null,
          child: SizedBox(
            width: 50,
            height: 50,
            child: Stack(
              alignment: Alignment.center,
              children: [
                SizedBox(
                  width: 40,
                  height: 40,
                  child: CircularProgressIndicator(
                    value: active ? progress / 100 : 0,
                    strokeWidth: 3,
                    backgroundColor: Colors.white.withValues(alpha: 0.3),
                    valueColor: AlwaysStoppedAnimation<Color>(scheme.primary),
                  ),
                ),
                active
                    ? Text(
                        '${progress.round()}%',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      )
                    : Icon(
                        Icons.download,
                        size: 20,
                        color: enabled ? scheme.primary : Colors.grey,
                      ),
              ],
            ),
          ),
        );
      },
    );
  }

  int _initialPage(int count, int savedPage) {
    final last = count > 0 ? count - 1 : 0;
    return switch (widget.adjacentVolumeStart) {
      AdjacentVolumeStart.first => 0,
      AdjacentVolumeStart.last => last,
      null => savedPage.clamp(0, last).toInt(),
    };
  }

  Future<void> _load() async {
    try {
      direction = AppSettingsStore.current.readingDirection.toLowerCase();
      if (!mounted) return;

      await getData();
      if (!mounted) return;
      await getChapters();
      if (!mounted) return;

      if (_isStreaming) {
        // Restore a saved page before waiting for the server to enumerate
        // the archive. This also works while the server is offline.
        final cachedCount = await ReaderPageCache.getPageCount(comicId);
        if (cachedCount != null && cachedCount > 0) {
          pageNums = cachedCount;
          final cachedIndex = _initialPage(
            pageNums,
            (await ReaderPageCache.getCurrentPage(comicId)) ?? pageNum,
          );
          final saved = await ReaderPageCache.getPage(comicId, cachedIndex);
          if (saved != null) {
            _pageCache[cachedIndex] = saved;
            _currentPage = cachedIndex;
            _chapterLabels
              ..clear()
              ..addAll(await ReaderPageCache.getChapterLabels(comicId));
            logger.d(
              'CbzReader: restored cached page $cachedIndex '
              'of volume $comicId without a network request',
            );
            _pageController = PageController(initialPage: _currentPage);
            if (!Platform.isAndroid) {
              SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
            }
            await _finishOpening();
            if (!mounted) return;
            if (widget.adjacentVolumeStart != null) saveProgress(_currentPage);
            // Reopening never needs the network for the retained page.
            // The cache is touched before adjacent-page prefetch begins.
            ReaderPageCache.touch(
              volumeId: comicId,
              pageCount: pageNums,
              currentPage: _currentPage,
            ).catchError((Object e) {
              logger.w('ReaderPageCache: could not touch volume: $e');
            });
            _precacheAround(_currentPage);
            // Caches created before chapter detection have no labels. Index
            // the archive after the first frame, without blocking page paint.
            if (_chapterLabels.isEmpty &&
                context.read<ConnectionManager>().status !=
                    ConnectionStatus.offline) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                _ensureStreamInitialized().catchError((Object error) {
                  logger.w('CbzReader: chapter index unavailable: $error');
                });
              });
            }
            // The retained image itself never waits for the server.
            return;
          }
        }
        _setOpeningState(ReaderOpeningState.loadingPage);
        await _ensureStreamInitialized();
      } else {
        await createPageList();
        var originalNames = pages;
        final namesFile = File('$path/.kurage-page-names.json');
        if (await namesFile.exists()) {
          try {
            final decoded = jsonDecode(await namesFile.readAsString());
            if (decoded is List &&
                decoded.length == pages.length &&
                decoded.every((value) => value is String)) {
              originalNames = decoded.cast<String>();
            }
          } catch (_) {}
        }
        _chapterLabels
          ..clear()
          ..addAll(_chaptersFromNames(originalNames));
      }

      _currentPage = _initialPage(pageNums, pageNum);
      _pageController = PageController(initialPage: _currentPage);
      if (_isStreaming || pages.isNotEmpty) {
        await ReaderPageCache.saveWindow(
          volumeId: comicId,
          pageCount: pageNums,
          currentPage: _currentPage,
          lastUsed: DateTime.now().millisecondsSinceEpoch,
          sourceFiles: const <int, File>{},
          chapterLabels: _chapterLabels,
        );
      }
      if (!Platform.isAndroid) {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }
      await _finishOpening();
      if (mounted) {
        if (widget.adjacentVolumeStart != null) saveProgress(_currentPage);
        _precacheAround(_currentPage);
      }
    } catch (e, s) {
      logger.e('CbzReader: load failed: $e\n$s');
      if (!mounted) return;
      final connection = context.read<ConnectionManager>();
      final session = _streamSession;
      if (session != null) {
        connection.reportConnectionFailure(e, session: session);
      }
      // Don't reverse the cover mid-expansion when the stream fails early.
      if (widget.openingReady?.value == false &&
          !(await _waitUntilCoverExpanded())) {
        return;
      }
      if (!mounted) return;
      final message =
          _isStreaming && connection.status == ConnectionStatus.offline
          ? 'Server is offline and this page is not cached'
          : _isStreaming && connection.status == ConnectionStatus.authFailed
          ? 'Jellyfin authentication failed'
          : classifyError(e).kind == AppErrorKind.invalidData
          ? 'Could not read this volume as a CBZ'
          : _isStreaming
          ? 'Could not load this volume from Jellyfin'
          : 'Could not open this volume';
      if (widget.continuingVolume && widget.onContinuationLoadFailed != null) {
        widget.onContinuationLoadFailed!();
      } else {
        final messenger = ScaffoldMessenger.of(context);
        final nav = Navigator.of(context);
        messenger.showSnackBar(
          SnackBar(
            content: Text(message),
            duration: const Duration(seconds: 3),
          ),
        );
        nav.pop();
      }
    }
  }

  /// Avoid competing with the 300ms cover expansion when decoding the
  /// initial reader page. Non-animated reader entry is unchanged.
  Future<bool> _waitUntilCoverExpanded() async {
    if (widget.openingReady == null) return true;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return false;

    final animation = ModalRoute.of(context)?.animation;
    if (animation == null || animation.status == AnimationStatus.completed) {
      return true;
    }
    if (animation.status == AnimationStatus.reverse ||
        animation.status == AnimationStatus.dismissed) {
      return false;
    }

    final done = Completer<void>();
    void onStatus(AnimationStatus status) {
      if (status == AnimationStatus.completed ||
          status == AnimationStatus.reverse ||
          status == AnimationStatus.dismissed) {
        if (!done.isCompleted) done.complete();
      }
    }

    animation.addStatusListener(onStatus);
    try {
      onStatus(animation.status); // Handle completion during registration.
      await done.future;
    } finally {
      animation.removeStatusListener(onStatus);
    }
    return mounted && animation.status == AnimationStatus.completed;
  }

  void _setOpeningState(ReaderOpeningState state) {
    if (mounted && widget.openingReady?.value == false) {
      widget.openingState?.value = state;
    }
  }

  /// Keep the cover visible until the page is decoded and painted.
  /// Without an opening route, preserve the existing loading behavior.
  Future<void> _finishOpening() async {
    if (widget.stagedContinuation && pageNums <= 0) {
      throw StateError('Adjacent volume contains no pages');
    }
    if (widget.openingReady != null && pageNums > 0) {
      if (!await _waitUntilCoverExpanded()) return;
      final file = await _loadPageFile(_currentPage);
      if (!mounted) return;
      final provider = FileImage(file);
      final status = PaintingBinding.instance.imageCache.statusForKey(provider);
      if (!status.keepAlive && !(status.live && !status.pending)) {
        _setOpeningState(ReaderOpeningState.loadingPage);
      }
      if (widget.stagedContinuation) {
        Object? decodeError;
        await precacheImage(
          provider,
          context,
          onError: (error, _) => decodeError = error,
        );
        final error = decodeError;
        if (error != null) throw error;
        // Continuous reading currently starts at the top of the viewport,
        // regardless of the saved page used by the opening predecode.
        if (mounted && direction == 'vertical' && _currentPage != 0) {
          final first = await _loadPageFile(0);
          if (!mounted) return;
          await precacheImage(
            FileImage(first),
            context,
            onError: (error, _) => decodeError = error,
          );
          final firstError = decodeError;
          if (firstError != null) throw firstError;
        }
      } else {
        await precacheImage(provider, context);
      }
    }
    if (!mounted) return;
    setState(() => _loading = false);
    // The transition should not fade away until the page widget has had a
    // frame to build with its now-decoded FileImage.
    if (widget.openingReady != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _setOpeningState(ReaderOpeningState.ready);
          widget.openingReady!.value = true;
          _updatePrefilterPause();
        }
      });
    }
  }

  Future<void> getData() async {
    final isar = Isar.getInstance();
    return await isar!.entrys.where().idEqualTo(comicId).findFirst().then((
      value,
    ) {
      if (!mounted) return;
      setState(() {
        pageNum = value!.pageNum;
        progress = value.progress;
        _isStreaming = !value.downloaded;
      });
    });
  }

  Future<void> getChapters() async {
    final isar = Isar.getInstance();
    final entry = await isar!.entrys.where().idEqualTo(comicId).findFirst();

    path = entry!.folderPath;
    logger.d("title: ${entry.title}");
    logger.d("folder path: ${entry.folderPath}");
    logger.d("downloaded: ${entry.downloaded}");

    if (entry.downloaded) {
      progress = entry.progress;
      pageNum = entry.pageNum;
    } else {
      // Streaming: initialize the stream
      await _initStream(entry);
    }
  }

  Future<void> _initStream(Entry entry) async {
    final session = SessionStore.current;
    _streamSession = session;
    final server = session.server;
    final headers = {'Authorization': session.authorization};

    _stream = CbzStream(
      url: server,
      itemId: entry.id,
      headers: headers,
      onPageFetched: () {
        if (mounted) {
          context.read<ConnectionManager>().reportConnectionSuccess(
            session: session,
          );
        }
      },
    );
  }

  /// Awaited precache of local extracted files (used when leaving streaming).
  Future<void> _precacheLocalAround(int index) async {
    if (pages.isEmpty) return;
    final start = (index - 1).clamp(0, pages.length - 1);
    final end = (index + 1).clamp(0, pages.length - 1);
    final futures = <Future<void>>[];
    for (int i = start; i <= end; i++) {
      futures.add(
        precacheImage(FileImage(File(pages[i])), context).catchError((e) {
          logger.e('Local precache error: $e');
        }),
      );
    }
    await Future.wait(futures);
  }

  void _onConnectionChanged() {
    final status = _connectionManager.status;
    if (status == ConnectionStatus.offline) {
      _observedOffline = true;
      return;
    }
    if (status != ConnectionStatus.online || !_observedOffline) return;
    _observedOffline = false;
    // A connection notification can arrive while a page load is completing.
    // Recover on the next frame, after the in-flight map has been updated.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _loading ||
          _exiting ||
          !_appResumed ||
          !_isStreaming ||
          widget.stagedContinuation ||
          _connectionManager.status != ConnectionStatus.online) {
        return;
      }
      _precacheAround(_currentPage, reconnected: true);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _canRecoverPage(
    int index,
    _PageLoadFailure failure, {
    bool prefetch = false,
    bool reconnected = false,
  }) {
    if (!_isStreaming || _exiting || !failure.retryable) return false;
    if (index == _currentPage && !failure.foregroundAttempted) return true;
    if (reconnected && !failure.reconnectRetried) return true;
    return prefetch &&
        !failure.foregroundAttempted &&
        !failure.prefetchRetried &&
        _connectionManager.status == ConnectionStatus.online &&
        DateTime.now().difference(failure.failedAt) >= _prefetchRetryCooldown;
  }

  void _precacheAround(int index, {bool reconnected = false}) {
    if (!mounted || pageNums == 0) return;
    final start = (index - 3).clamp(0, pageNums - 1).toInt();
    final end = (index + 3).clamp(0, pageNums - 1).toInt();
    var recovering = false;
    for (int i = start; i <= end; i++) {
      final failure = _failedPageLoads[i];
      if (failure != null) {
        if (!_canRecoverPage(
          i,
          failure,
          prefetch: true,
          reconnected: reconnected,
        )) {
          continue;
        }
        recovering = true;
      }
      // _loadPageFile now waits for the durable copy. This is a read-through
      // cache, not an independent background snapshot of a temporary file.
      _loadPageFile(i, prefetch: true, reconnected: reconnected)
          .then((file) {
            if (mounted) {
              precacheImage(FileImage(file), context).catchError((
                Object error,
              ) {
                logger.w('CbzReader: image precache failed: $error');
              });
            }
          })
          .catchError((Object _) {});
    }
    // A failed page may already have an error widget rather than a builder
    // attached to the new future. Rebind it when a recovery starts.
    if (recovering && mounted && !_loading) setState(() {});
    _schedulePrefilterWindow(index);
  }

  void _schedulePrefilterWindow(int index) {
    if (!mounted || Platform.isLinux || direction == 'vertical') return;
    final size = MediaQuery.sizeOf(context);
    final ratio = MediaQuery.devicePixelRatioOf(context);
    _prefilter.configure(
      indices:
          (_prefilterHasNavigated
                  ? [
                      index,
                      index + _prefilterStep,
                      index - _prefilterStep,
                      index + 2 * _prefilterStep,
                      index - 2 * _prefilterStep,
                      index + 3 * _prefilterStep,
                    ]
                  : [
                      index,
                      index + 1,
                      index - 1,
                      index + 2,
                      index - 2,
                      index + 3,
                    ])
              .where((i) => i > 0 && i < pageNums)
              .toList(),
      currentIndex: _currentPage,
      readingStep: _prefilterStep,
      width: (size.width * ratio).round(),
      height: (size.height * ratio).round(),
      load: _loadPageFile,
    );
    // Let the current frame and the opening route settle first.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updatePrefilterPause();
    });
  }

  void _updatePrefilterPause() {
    if (!mounted) return;
    final touches = _readerTouches.isNotEmpty;
    final opening = widget.openingReady?.value == false;
    final tapActive = _tapTicker.isActive;
    // Targeted resizes may run during tap animation, but not drag scrolling.
    final hardPaused =
        !_appResumed ||
        touches ||
        opening ||
        _volumeSwipePending ||
        widget.stagedContinuation ||
        (_pagerScrolling && !tapActive);
    _prefilter.setActivity(
      hardPaused: hardPaused,
      allowTapFinishDuringTouch:
          tapActive &&
          _readerTouches.length == 1 &&
          !opening &&
          !_zoomScrollLocked &&
          !_edgePageTurnPending &&
          !_volumeSwipePending,
      tapActive: tapActive,
      tapTarget: _tapQueue.isNotEmpty ? _tapQueue.first : _tapLegTarget,
    );
  }

  Future<File> _loadPageFile(
    int index, {
    bool prefetch = false,
    bool reconnected = false,
    bool manual = false,
  }) {
    final existing = _pageLoads[index];
    if (existing != null) return existing;
    final failure = _failedPageLoads[index];
    if (failure != null &&
        !manual &&
        !_canRecoverPage(
          index,
          failure,
          prefetch: prefetch,
          reconnected: reconnected,
        )) {
      return Future<File>.error(failure.error);
    }
    _failedPageLoads.remove(index);
    final streaming = _isStreaming;
    final previous = manual ? null : failure;
    final foreground = manual || index == _currentPage;
    var foregroundAttempted =
        foreground || (previous?.foregroundAttempted ?? false);
    final reconnectRetried =
        (previous?.reconnectRetried ?? false) ||
        (previous != null && reconnected);
    final prefetchRetried =
        (previous?.prefetchRetried ?? false) ||
        (previous != null && !foreground && !reconnected);
    Future<File> load() async {
      while (true) {
        try {
          final file = await _resolvePageFile(index);
          _failedPageLoads.remove(index);
          return file;
        } catch (error) {
          logger.w('CbzReader: could not load page ${index + 1}: $error');
          // A speculative request can become the visible page while in flight.
          // Give it its foreground attempt without replacing the shared future.
          if (mounted &&
              !_exiting &&
              streaming &&
              _isStreaming &&
              !foregroundAttempted &&
              index == _currentPage &&
              isRetryableTransferError(error)) {
            foregroundAttempted = true;
            continue;
          }
          if (mounted && streaming == _isStreaming) {
            _failedPageLoads[index] = _PageLoadFailure(
              error,
              foregroundAttempted: foregroundAttempted,
              prefetchRetried: prefetchRetried,
              reconnectRetried: reconnectRetried,
            );
            final session = _streamSession;
            if (!_loading && _isStreaming && session != null) {
              _connectionManager.reportConnectionFailure(
                error,
                session: session,
              );
            }
          }
          rethrow;
        }
      }
    }

    late final Future<File> tracked;
    tracked = load().whenComplete(() {
      // Returning the removed Future from whenComplete would make it await
      // itself forever. The cleanup callback must return void.
      _pageLoads.remove(index);
    });
    _pageLoads[index] = tracked;
    return tracked;
  }

  Future<File> _persistPage(int index, File file) async {
    try {
      await ReaderPageCache.saveWindow(
        volumeId: comicId,
        pageCount: pageNums,
        currentPage: _currentPage,
        lastUsed: DateTime.now().millisecondsSinceEpoch,
        sourceFiles: <int, File>{index: file},
        // An older network request must not move the reading position back.
        updatePosition: false,
      );
      final durable = await ReaderPageCache.getPage(comicId, index);
      if (durable != null) {
        _pageCache[index] = durable;
        return durable;
      }
    } catch (error) {
      // A storage failure should not prevent displaying a page fetched from
      // the server or loaded from the downloaded volume.
      logger.w('ReaderPageCache: failed to retain page $index: $error');
    }
    _pageCache[index] = file;
    return file;
  }

  Future<File> _resolvePageFile(int index) async {
    if (index < 0 || index >= pageNums) {
      throw RangeError('Invalid page index: $index');
    }
    // Always prefer durable pages before checking the stream. Flutter can
    // discard its decoded image cache without affecting these files.
    final retained = _pageCache[index];
    if (retained != null && await retained.exists()) {
      // Local downloaded files also need a recovery copy.
      if (!_isStreaming &&
          index < pages.length &&
          retained.path == pages[index]) {
        return _persistPage(index, retained);
      }
      return retained;
    }
    final saved = await ReaderPageCache.getPage(comicId, index);
    if (saved != null) {
      _pageCache[index] = saved;
      return saved;
    }
    if (!_isStreaming && index < pages.length) {
      final local = File(pages[index]);
      if (await local.exists()) return _persistPage(index, local);
    }
    if (_isStreaming) {
      _setOpeningState(ReaderOpeningState.loadingPage);
      await _ensureStreamInitialized();
      final temporary = await _stream!.getPage(index);
      // Do not let FutureBuilder render the page until its recovery copy has
      // been written. dispose() waits for these loads before stream.clear().
      return _persistPage(index, temporary);
    }
    throw StateError('No local or saved page exists for page $index');
  }

  /// Infer chapters using explicit chapter markers in an image's filename or
  /// archive folder, e.g. "Chapter 12/003.jpg", "ch_12_page_003.png",
  /// or "c001 - p000.png".
  /// Ordinary page numbers alone are not chapter numbers.
  Map<int, String> _chaptersFromNames(Iterable<String> names) {
    final marker = RegExp(
      r'(?:^|[/\\\s._\-\[(])(?:chapter|chap|ch|c)[\s._:#\-]*0*(\d+(?:\.\d+)?)',
      caseSensitive: false,
    );
    final result = <int, String>{};
    String? chapter;
    var index = 0;
    for (final name in names) {
      final match = marker.firstMatch(name);
      if (match != null) chapter = 'Chapter ${match.group(1)}';
      if (chapter != null) result[index] = chapter;
      index++;
    }
    return result;
  }

  Future<void> _ensureStreamInitialized() async {
    final existing = _streamInitialization;
    if (existing != null) return existing;
    final stream = _stream;
    if (stream == null) throw StateError('No streaming reader is available');
    Future<void> initializeStream() async {
      final previousCleanup = _cleanupByVolume[comicId];
      if (previousCleanup != null) {
        try {
          await previousCleanup;
        } catch (error) {
          logger.w('CbzReader: previous cleanup failed: $error');
        }
      }
      await stream.init();
      final chapters = _chaptersFromNames(
        List<String>.generate(
          stream.pageCount,
          (i) => stream.pageName(i) ?? '',
        ),
      );
      _chapterLabels
        ..clear()
        ..addAll(chapters);
      if (mounted && !_loading) setState(() {});
      if (stream.pageCount > 0 && chapters.isNotEmpty) {
        await ReaderPageCache.saveWindow(
          volumeId: comicId,
          pageCount: stream.pageCount,
          currentPage: pageNum,
          lastUsed: DateTime.now().millisecondsSinceEpoch,
          sourceFiles: const <int, File>{},
          chapterLabels: chapters,
          updatePosition: false,
        );
      }
      if (stream.pageCount > 0 && pageNums != stream.pageCount) {
        pageNums = stream.pageCount;
        if (mounted) setState(() {});
      }
    }

    final initialization = initializeStream();
    _streamInitialization = initialization;
    try {
      await initialization;
    } catch (_) {
      if (identical(_streamInitialization, initialization)) {
        _streamInitialization = null;
      }
      rethrow;
    }
  }

  void _clearStreamAfterPageWork(CbzStream? stream) {
    if (stream == null) return;
    final pending = _pageLoads.values.toList();
    final initialization = _streamInitialization;
    Future<void> finishAndClear() async {
      // The index operation may still be populating _cacheDir.
      if (initialization != null) {
        try {
          await initialization;
        } catch (_) {
          // A failed initialization has no valid index to save.
        }
      }
      // The reader is only allowed to display fetched pages after this
      // read-through loader writes its durable copy.
      for (final job in pending) {
        try {
          await job;
        } catch (_) {
          // Failed fetches have nothing to persist.
        }
      }
      await stream.clear();
    }

    final cleanup = finishAndClear();
    _cleanupByVolume[comicId] = cleanup;
    cleanup
        .then((_) {
          if (identical(_cleanupByVolume[comicId], cleanup)) {
            _cleanupByVolume.remove(comicId);
          }
        })
        .catchError((Object error) {
          if (identical(_cleanupByVolume[comicId], cleanup)) {
            _cleanupByVolume.remove(comicId);
          }
          logger.w('CbzReader: stream cleanup failed: $error');
        });
  }

  void _onDownloadQueueChanged() {
    for (final job in DownloadQueue.instance.jobs) {
      if (job.id != comicId ||
          job.state == DownloadJobState.failed ||
          job.state == DownloadJobState.canceling ||
          job.state == DownloadJobState.canceled) {
        continue;
      }
      final completion = job.result;
      if (!identical(_observedDownload, completion)) {
        _observedDownload = completion;
        unawaited(_switchToLocalOnCompletion(completion));
      }
      break;
    }
  }

  Future<void> _switchToLocalOnCompletion(Future<Entry?> completion) async {
    try {
      final downloaded = await completion;
      if (downloaded == null) return;
      await _initialLoad;
      if (!mounted || !_isStreaming) return;
      setState(() => _switchingToLocal = true);
      await createPageList();
      if (!mounted) return;
      await _precacheLocalAround(_currentPage);
      if (!mounted) return;
      setState(() {
        _isStreaming = false;
        _switchingToLocal = false;
        _failedPageLoads.clear();
      });
      _pageCache.clear();
      _prefilter.clear();
      _precacheAround(_currentPage);
      final stream = _stream;
      _stream = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _clearStreamAfterPageWork(stream);
      });
    } catch (error) {
      logger.e('CbzReader: download completion failed: $error');
    } finally {
      if (mounted && _switchingToLocal) {
        setState(() => _switchingToLocal = false);
      }
    }
  }

  Future<void> _downloadInBackground() async {
    try {
      final isar = Isar.getInstance();
      final entry = await isar?.entrys.where().idEqualTo(comicId).findFirst();
      if (entry == null || !mounted) return;
      DownloadQueue.instance.enqueue(entry);
      _onDownloadQueueChanged();
    } catch (error) {
      logger.e('CbzReader: could not enqueue download: $error');
    }
  }

  Future<void> createPageList() async {
    final isar = Isar.getInstance();
    final entry = await isar!.entrys.where().idEqualTo(comicId).findFirst();

    path = entry!.folderPath;

    await getChaptersFromDirectory(Directory(path));
    logger.d("chapters: $path");

    List<String> formats = [
      ".jpg",
      ".jpeg",
      ".png",
      ".gif",
      ".webp",
      ".bmp",
      ".tiff",
    ];

    List<String> pageFiles = [];
    for (var chapter in [path]) {
      List<String> files = Directory(
        chapter,
      ).listSync().map((e) => e.path).toList();
      for (var file in files) {
        if (formats.any((element) => file.toLowerCase().endsWith(element))) {
          pageFiles.add(file);
        }
      }
    }
    pageFiles.sort();
    pages = pageFiles;
    pageNums = pageFiles.length;
  }

  Future<void> getChaptersFromDirectory(FileSystemEntity directory) async {
    List<String> fileTypes = [
      '.jpg',
      '.jpeg',
      '.png',
      '.gif',
      '.webp',
      '.bmp',
      '.tiff',
    ];

    if (fileTypes.any(
      (fileType) => directory.path.toLowerCase().endsWith(fileType),
    )) {
      // It's a file, not a directory
      return;
    } else {
      List<FileSystemEntity> files = [];
      try {
        files = Directory(directory.path).listSync();
        for (var file in files) {
          await getChaptersFromDirectory(file);
        }
      } catch (e) {
        logger.d("Error: not a valid directory, its a file");
      }
    }
  }

  // Both local persistence and server reporting are ordered by the observed
  // page changes, not by whichever asynchronous Isar query finishes first.
  void saveProgress(int page) {
    // Queue immediately so rapid Isar writes cannot reorder server positions.
    unawaited(
      updatePagenum(comicId, page).catchError((Object error) {
        logger.w('Could not queue page progress: $error');
      }),
    );
    _pendingLocalPage = page;
    if (!_savingLocalProgress) unawaited(_saveLocalProgress());
  }

  Future<void> _saveLocalProgress() async {
    _savingLocalProgress = true;
    try {
      while (_pendingLocalPage != null) {
        final page = _pendingLocalPage!;
        _pendingLocalPage = null;
        try {
          final isar = Isar.getInstance();
          if (isar == null) return;
          final entry = await isar.entrys
              .where()
              .idEqualTo(comicId)
              .findFirst();
          if (entry == null) return;
          entry.pageNum = page;
          // Page indices are zero-based: the final page is pageNums - 1.
          // Reaching it must complete the volume, without changing the
          // existing percentage calculation for earlier pages.
          entry.progress = pageNums > 0 && page >= pageNums - 1
              ? 100.0
              : (page / (pageNums > 0 ? pageNums : 1)) * 100;
          await isar.writeTxn(() async => isar.entrys.put(entry));
          logger.d('saved progress: page $page / $pageNums');
        } catch (error) {
          logger.w('Could not save local page progress: $error');
        }
      }
    } finally {
      _savingLocalProgress = false;
    }
  }

  void _handleTap(TapUpDetails details) {
    // A side tap is an explicit page-turn command, even at 5x zoom.
    // Ignore taps only during/after multitouch or a boundary page-turn drag.
    if (_gestureHadMultitouch || _edgeTurnConsumed || _edgePageTurnPending) {
      return;
    }
    final screenWidth = MediaQuery.of(context).size.width;
    final tapX = details.globalPosition.dx;
    final zone = screenWidth * 0.2;

    final isLeftTap = tapX < zone;
    final isRightTap = tapX > screenWidth - zone;

    if (!isLeftTap && !isRightTap) {
      _toggleOverlay(fromGesture: true);
      return;
    }

    final goForward = direction == 'rtl' ? isLeftTap : isRightTap;
    _queuePage(goForward ? 1 : -1);
  }

  void _onWheelScroll(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || _exiting || _zoomScrollLocked) return;
    final delta = event.scrollDelta.dy;
    if (delta == 0) return;

    final now = DateTime.now();
    if (_lastWheelEvent == null ||
        now.difference(_lastWheelEvent!) > const Duration(milliseconds: 250) ||
        _wheelDelta * delta < 0) {
      _wheelDelta = 0;
    }
    _lastWheelEvent = now;
    // Avoid turning multiple pages from one burst of fine-grained scroll data.
    if (_lastWheelTurn != null &&
        now.difference(_lastWheelTurn!) < const Duration(milliseconds: 180)) {
      return;
    }
    _wheelDelta += delta;
    if (_wheelDelta.abs() < 100) return;
    _stepPage(_wheelDelta > 0 ? 1 : -1);
    _wheelDelta = 0;
    _lastWheelTurn = now;
  }

  KeyEventResult _onReaderKey(KeyEvent event) {
    if (widget.stagedContinuation) return KeyEventResult.ignored;
    if (event is KeyUpEvent) _readerPageKeys.remove(event.physicalKey);
    if (!mounted ||
        _exiting ||
        !_appResumed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (direction != 'vertical' &&
        (key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight)) {
      if (_loading || _volumeSwipePending) return KeyEventResult.handled;
      if (event is KeyDownEvent && !event.synthesized) {
        _readerPageKeys.add(event.physicalKey);
      }
      if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
          _readerPageKeys.contains(event.physicalKey)) {
        final forward =
            key ==
            (direction == 'rtl'
                ? LogicalKeyboardKey.arrowLeft
                : LogicalKeyboardKey.arrowRight);
        _stepPage(forward ? 1 : -1, allowAdjacent: true);
      }
      return KeyEventResult.handled;
    }
    if (_volumeSwipePending && key == LogicalKeyboardKey.keyO) {
      return KeyEventResult.handled;
    }
    if (_loading || key != LogicalKeyboardKey.keyO) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent && !event.synthesized) {
      _toggleOverlay();
    }
    return KeyEventResult.handled;
  }

  bool _onGamepad(String action, bool pressed) {
    if (widget.stagedContinuation) return false;
    if (!pressed ||
        !mounted ||
        _loading ||
        _exiting ||
        !_appResumed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }

    if (_volumeSwipePending && action != 'back' && action != 'help') {
      return true;
    }
    switch (action) {
      case 'left' || 'right':
        if (direction == 'vertical') return false;
        final forward = action == (direction == 'rtl' ? 'left' : 'right');
        _stepPage(forward ? 1 : -1, allowAdjacent: true);
        return true;
      case 'up' || 'down':
        if (direction != 'vertical') return false;
        _scrollVertical(action == 'down' ? 1 : -1);
        return true;
      case 'l1' || 'r1':
        if (direction == 'vertical') {
          _scrollVertical(action == 'r1' ? 1 : -1);
        } else {
          final forward = action == (direction == 'rtl' ? 'l1' : 'r1');
          _stepPage(forward ? 1 : -1, allowAdjacent: true);
        }
        return true;
      case 'confirm' || 'menu':
        _toggleOverlay();
        return true;
      case 'back':
        _exit();
        return true;
    }
    return false;
  }

  void _scrollVertical(int step) {
    if (_zoomScrollLocked || !_verticalScrollController.hasClients) return;
    final position = _verticalScrollController.position;
    final target = (position.pixels + step * position.viewportDimension * 0.85)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (target == position.pixels) return;
    unawaited(
      _verticalScrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  // Direct desktop turns must not wait behind animated edge-tap turns.
  void _stepPage(int delta, {bool allowAdjacent = false}) {
    final controller = _pageController;
    if (_volumeSwipePending ||
        controller == null ||
        !controller.hasClients ||
        pageNums == 0) {
      return;
    }
    final position = controller.page ?? _currentPage.toDouble();
    final current = position.round();
    final target = current + delta;
    if (target < 0 || target >= pageNums) {
      final adjacentTitle = delta > 0
          ? widget.nextVolumeTitle
          : widget.previousVolumeTitle;
      final adjacentAction = delta > 0
          ? widget.onNextVolume
          : widget.onPreviousVolume;
      if (allowAdjacent &&
          Platform.isLinux &&
          adjacentTitle != null &&
          adjacentAction != null &&
          (position - current).abs() < 0.02) {
        _cancelTapAnimation();
        _readerPageKeys.clear();
        unawaited(_openAdjacentVolume(delta, fromDesktop: true));
      }
      return;
    }
    _cancelTapAnimation();
    controller.jumpToPage(target);
  }

  void _queuePage(int delta) {
    final c = _pageController;
    if (c == null || !c.hasClients) return;

    if (!_tapTicker.isActive) _lastTarget = _currentPage;

    final target = _lastTarget + delta;
    if (target < 0 || target >= (pageNums > 0 ? pageNums : 1)) return;
    _lastTarget = target;

    if (_tapTicker.isActive) {
      _tapQueue.add(target);
      _updatePrefilterPause();
    } else {
      _startLeg(target);
      _lastTick = Duration.zero;
      _tapTicker.start();
      _updatePrefilterPause();
    }
  }

  void _startLeg(int page) {
    _tapLegTarget = page;
    final c = _pageController!;
    _from = c.position.pixels;
    _to = page * c.position.viewportDimension * c.viewportFraction;
    _t = 0;
    _legCurve = _tapQueue.isNotEmpty ? Curves.linear : Curves.easeOutCubic;
  }

  void _onTapTick(Duration elapsed) {
    final c = _pageController;
    if (c == null || !c.hasClients) {
      _cancelTapAnimation();
      return;
    }

    final dt = elapsed - _lastTick;
    _lastTick = elapsed;

    final dur =
        (_tapQueue.isNotEmpty ? _fastDuration : _normalDuration).inMicroseconds;
    _t += dt.inMicroseconds / dur;

    if (_t >= 1) {
      c.jumpTo(_to);
      if (_tapQueue.isEmpty) {
        _tapTicker.stop();
        _tapLegTarget = null;
        _updatePrefilterPause();
        return;
      }
      final overflow = _t - 1;
      _startLeg(_tapQueue.removeFirst());
      _updatePrefilterPause();
      _t = overflow.clamp(0.0, 0.99).toDouble();
    }

    c.jumpTo(_from + (_to - _from) * _legCurve.transform(_t));
  }

  void _cancelTapAnimation() {
    if (_tapTicker.isActive) _tapTicker.stop();
    _tapQueue.clear();
    _tapLegTarget = null;
    _updatePrefilterPause();
  }

  // Suspend page scrolling on the second pointer, including mid-swipe.
  // Single-finger page dragging remains in the normal PageView path.
  void _setZoomScrollLocked(bool locked, int index) {
    if (!mounted || _zoomScrollLocked == locked) return;
    if (locked) {
      _cancelTapAnimation();
      if (_verticalScrollController.hasClients) {
        final position = _verticalScrollController.position;
        if (position is ScrollPositionWithSingleContext) {
          position.goIdle();
        }
      }
      final controller = _pageController;
      if (controller != null && controller.hasClients) {
        final page = controller.page ?? _currentPage.toDouble();
        if ((page - index).abs() > 0.01) {
          // A second finger can arrive halfway through a swipe. Finish on
          // the touched page before manipulating its image.
          controller.jumpToPage(index);
        } else {
          final position = controller.position;
          if (position is ScrollPositionWithSingleContext) {
            position.goIdle(); // Stop an existing page drag.
          }
        }
      }
    }
    setState(() => _zoomScrollLocked = locked);
  }

  // Find the page under the FIRST pointer, before a page swipe can move it.
  // This also supports vertical scrolling, where _currentPage is not updated.
  int? _pageAt(Offset point) {
    for (final entry in _zoomPageKeys.entries) {
      if (entry.value.currentState?.containsGlobalPoint(point) ?? false) {
        return entry.key;
      }
    }
    return null;
  }

  ReaderPinchZoomState? _zoomState(int? index) =>
      index == null ? null : _zoomPageKeys[index]?.currentState;

  void _readerPointerDown(PointerDownEvent event) {
    if (_readerTouches.isEmpty) {
      final zoom = _zoomState(_activeZoomPage);
      zoom?.stopInertia();
      _panVelocityTracker = _zoomScrollLocked && (zoom?.isZoomed ?? false)
          ? (VelocityTracker.withKind(event.kind)
              ..addPosition(event.timeStamp, event.position))
          : null;
      _gestureHadMultitouch = false;
      // A page-turn gesture that arrives at a boundary is not allowed to
      // change volumes. Sample both boundaries at the *start* of this touch.
      final vertical = direction == 'vertical';
      final controller = _pageController;
      final atStart = vertical
          ? (_verticalScrollController.hasClients &&
                _verticalScrollController.position.extentBefore <= 1)
          : (controller != null &&
                controller.hasClients &&
                _currentPage == 0 &&
                (controller.page ?? _currentPage.toDouble()).abs() < 0.02);
      final atEnd = vertical
          ? (_verticalScrollController.hasClients &&
                _verticalScrollController.position.extentAfter <= 1)
          : (controller != null &&
                controller.hasClients &&
                _currentPage == pageNums - 1 &&
                ((controller.page ?? _currentPage.toDouble()) - (pageNums - 1))
                        .abs() <
                    0.02);
      final eligible =
          !_volumeSwipePending &&
          pageNums > 0 &&
          !_zoomScrollLocked &&
          !(_zoomState(_activeZoomPage)?.isZoomed ?? false);
      _canSwipeNext = eligible && atEnd && widget.onNextVolume != null;
      _canSwipePrevious =
          eligible && atStart && widget.onPreviousVolume != null;
      _volumeSwipeDelta = 0;
      _edgeTurnConsumed = false;
      _firstTouchPage = _activeZoomPage ?? _pageAt(event.position);
      // Take a snapshot of the boundaries BEFORE any movement. Reaching an
      // edge during this gesture must not trigger an unexpected page turn.
      _singleFingerStart = event.position;
      _volumeSwipeOrigin = event.position;
      _volumeSwipeReversal = 0;
      _edgePositiveAtStart =
          !_edgePageTurnPending &&
          (zoom?.atPanBoundary(vertical: vertical, positive: true) ?? false);
      _edgeNegativeAtStart =
          !_edgePageTurnPending &&
          (zoom?.atPanBoundary(vertical: vertical, positive: false) ?? false);
    }
    _readerTouches[event.pointer] = event.position;
    _updatePrefilterPause();
    if (_readerTouches.length == 2) {
      _panVelocityTracker = null;
      _gestureHadMultitouch = true;
      _canSwipeNext = false;
      _canSwipePrevious = false;
      if (_volumeSwipeDelta != 0) {
        setState(() => _volumeSwipeDelta = 0);
      }
      _edgePositiveAtStart = false;
      _edgeNegativeAtStart = false;
      var index = _firstTouchPage ?? _currentPage;
      // The first page may have left the viewport during a fast drag.
      if (_zoomState(index) == null) {
        index = _pageAt(event.position) ?? _currentPage;
      }
      final target = _zoomState(index);
      if (target == null) return; // The page image is still loading.
      _activeZoomPage = index;
      // Cancels an already-running PageView drag *synchronously*, before any
      // pinch movement. Locks the pager until ALL fingers have been lifted.
      _setZoomScrollLocked(true, index);
      final points = _readerTouches.values.take(2).toList();
      target.beginPinch(points[0], points[1]);
    }
  }

  void _readerPointerMove(PointerMoveEvent event) {
    final previous = _readerTouches[event.pointer];
    if (previous == null) return;
    _readerTouches[event.pointer] = event.position;
    if (_readerTouches.length == 1 && !_gestureHadMultitouch) {
      _panVelocityTracker?.addPosition(event.timeStamp, event.position);
    }

    // A reversal cancels the armed transition immediately. Start a fresh
    // 72px pull from the reversal point without requiring another touch.
    if ((_canSwipeNext || _canSwipePrevious) &&
        _readerTouches.length == 1 &&
        !_gestureHadMultitouch &&
        !_edgePageTurnPending) {
      final vertical = direction == 'vertical';
      final step = event.position - previous;
      final forwardStep = vertical
          ? -step.dy
          : (direction == 'rtl' ? step.dx : -step.dx);
      if (_volumeSwipeDelta != 0 && forwardStep * _volumeSwipeDelta < 0) {
        // A tiny reverse movement can be touch jitter while holding still.
        _volumeSwipeReversal -= forwardStep * _volumeSwipeDelta;
        if (_volumeSwipeReversal >= 6) {
          _volumeSwipeOrigin = event.position;
          _volumeSwipeReversal = 0;
          setState(() => _volumeSwipeDelta = 0);
        }
      } else {
        _volumeSwipeReversal = 0;
        final start = _volumeSwipeOrigin;
        if (start != null) {
          final travel = event.position - start;
          final forward = vertical
              ? -travel.dy
              : (direction == 'rtl' ? travel.dx : -travel.dx);
          final cross = vertical ? travel.dx.abs() : travel.dy.abs();
          final directionDelta = forward > 0 ? 1 : -1;
          final available = directionDelta == 1
              ? _canSwipeNext
              : _canSwipePrevious;
          final armed =
              available && forward.abs() >= 72 && forward.abs() > cross * 1.3;
          final nextDelta = armed ? directionDelta : 0;
          if (_volumeSwipeDelta != nextDelta) {
            setState(() => _volumeSwipeDelta = nextDelta);
          }
        }
      }
    }

    final state = _zoomState(_activeZoomPage);
    if (state == null) return;
    if (_readerTouches.length >= 2) {
      final points = _readerTouches.values.take(2).toList();
      state.updatePinch(points[0], points[1]);
    } else if (_zoomScrollLocked &&
        _readerTouches.length == 1 &&
        !_edgeTurnConsumed &&
        !_edgePageTurnPending) {
      if (!_gestureHadMultitouch &&
          _tryBoundaryPageTurn(state, event.position)) {
        return; // Don't also pan the image on the page-turning movement.
      }
      // Pan immediately. Inward drags at an edge remain normal image pans.
      state.pan(event.position - previous);
    }
  }

  // Horizontal in paged mode; vertical in continuous-reading mode. This is
  // pointer-level handling, so it doesn't add a gesture-recognizer delay.
  bool _tryBoundaryPageTurn(ReaderPinchZoomState state, Offset position) {
    final start = _singleFingerStart;
    if (start == null || !state.isZoomed) return false;
    final travel = position - start;
    final vertical = direction == 'vertical';
    final main = vertical ? travel.dy : travel.dx;
    final cross = vertical ? travel.dx : travel.dy;

    // Moving inward disqualifies that edge for the rest of this touch.
    if (main < -12) _edgePositiveAtStart = false;
    if (main > 12) _edgeNegativeAtStart = false;
    // A substantially diagonal gesture is a pan, not a page turn.
    if (cross.abs() > 32 && cross.abs() > main.abs() * 0.7) {
      _edgePositiveAtStart = false;
      _edgeNegativeAtStart = false;
    }
    const swipeDistance = 56.0; // logical pixels
    if (main.abs() < swipeDistance || main.abs() < cross.abs() * 1.3) {
      return false;
    }

    final outward = main > 0 ? _edgePositiveAtStart : _edgeNegativeAtStart;
    if (!outward) return false;
    final delta = vertical
        ? (main > 0 ? -1 : 1)
        : ((main > 0) == (direction == 'rtl') ? 1 : -1);
    final source = _activeZoomPage ?? _currentPage;
    final target = source + delta;
    if (target < 0 || target >= pageNums) return false;
    if (vertical && _verticalPageKeys[target]?.currentContext == null) {
      return false; // Don't consume a swipe when the target has no layout.
    }

    _edgeTurnConsumed = true; // At most one page for this entire touch.
    _edgePageTurnPending = true;
    if (vertical) {
      unawaited(_turnVerticalZoomPage(target));
    } else {
      _queuePage(delta); // Keep the existing tap-turn ticker/animation.
    }
    return true;
  }

  Future<void> _turnVerticalZoomPage(int target) async {
    final targetContext = _verticalPageKeys[target]?.currentContext;
    if (targetContext == null) {
      _edgePageTurnPending = false;
      return;
    }
    var succeeded = false;
    try {
      await Scrollable.ensureVisible(
        targetContext,
        duration: _normalDuration,
        curve: Curves.easeOutCubic,
        alignment: 0,
      );
      succeeded = true;
    } catch (error) {
      logger.w('CbzReader: zoomed vertical page turn failed: $error');
    }
    if (!mounted) return;
    _zoomState(_activeZoomPage)?.reset();
    _activeZoomPage = null;
    _edgePageTurnPending = false;
    _setZoomScrollLocked(_readerTouches.isNotEmpty, target);
    if (!succeeded) return;
    setState(() => _currentPage = target);
    saveProgress(target);
    _precacheAround(target);
  }

  void _readerPointerEnd(PointerEvent event, {bool cancelled = false}) {
    if (_readerTouches.remove(event.pointer) == null) return;
    if (_readerTouches.isEmpty && !cancelled && !_gestureHadMultitouch) {
      _panVelocityTracker?.addPosition(event.timeStamp, event.position);
    }
    _updatePrefilterPause();
    if (_readerTouches.length >= 2) {
      // A third finger can replace a lifted pointer without scale jumping.
      final points = _readerTouches.values.take(2).toList();
      _zoomState(_activeZoomPage)?.beginPinch(points[0], points[1]);
      return;
    }
    if (_readerTouches.isNotEmpty) return;

    final velocity =
        _panVelocityTracker?.getVelocity().pixelsPerSecond ?? Offset.zero;
    _panVelocityTracker = null;

    final volumeDelta =
        !cancelled &&
            !_gestureHadMultitouch &&
            !_zoomScrollLocked &&
            !_edgePageTurnPending &&
            !_volumeSwipePending
        ? _volumeSwipeDelta
        : 0;
    _canSwipeNext = false;
    _canSwipePrevious = false;
    if (_volumeSwipeDelta != 0) {
      setState(() => _volumeSwipeDelta = 0);
    }
    if (volumeDelta != 0) unawaited(_openAdjacentVolume(volumeDelta));

    // Do NOT unlock when the second finger is lifted: the original finger
    // may still be moving, which must not turn the page at 1x.
    _firstTouchPage = null;
    _singleFingerStart = null;
    _volumeSwipeOrigin = null;
    _volumeSwipeReversal = 0;
    _edgePositiveAtStart = false;
    _edgeNegativeAtStart = false;
    if (_edgePageTurnPending) return; // Wait for page transition to finish.
    final state = _zoomState(_activeZoomPage);
    if (state?.isZoomed != true) {
      state?.reset(); // Snap sub-pixel residual scaling back to exactly 1x.
      _activeZoomPage = null;
      _setZoomScrollLocked(false, _currentPage);
    } else if (!cancelled && !_gestureHadMultitouch && !_edgeTurnConsumed) {
      state?.startInertia(velocity);
    }
    // Keep _gestureHadMultitouch set until the NEXT pointer down, so a tap
    // callback from the just-finished gesture cannot queue a page turn.
  }

  void _showVolumeMessage(String message) {
    _volumeSwipeMessageTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _volumeSwipePending = false;
      _volumeSwipeDelta = 0;
      _volumeSwipeMessage = message;
    });
    _updatePrefilterPause();
    _volumeSwipeMessageTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _volumeSwipeMessage = null);
    });
  }

  Future<void> _openAdjacentVolume(
    int delta, {
    bool fromDesktop = false,
  }) async {
    if (_volumeSwipePending) return;
    final next = delta > 0;
    final title = next ? widget.nextVolumeTitle : widget.previousVolumeTitle;
    final action = next ? widget.onNextVolume : widget.onPreviousVolume;
    if (title == null || action == null) {
      _showVolumeMessage(next ? 'End of series' : 'Beginning of series');
      return;
    }
    _volumeSwipeMessageTimer?.cancel();
    setState(() {
      _volumeSwipePending = true;
      _volumeSwipeMessage = null;
      _volumeSwipeDelta = 0; // The pull indicator ends on release.
    });
    _updatePrefilterPause();
    // Vertical reading has no per-page onPageChanged callback. Reaching the
    // bottom and deliberately advancing completes this volume as well.
    if (next && direction == 'vertical' && pageNums > 0) {
      saveProgress(pageNums - 1);
    }
    try {
      final error = await action(fromDesktop);
      // Success replaces this keyed reader; do not flash a message on success.
      if (mounted && !_exiting && error != null) _showVolumeMessage(error);
    } catch (error) {
      logger.w('CbzReader: adjacent volume unavailable: $error');
      if (!_exiting) {
        _showVolumeMessage(
          'Could not open ${next ? 'next' : 'previous'} volume',
        );
      }
    }
  }

  Widget _volumeSwipePill() {
    final next = _volumeSwipeDelta >= 0;
    final title = next ? widget.nextVolumeTitle : widget.previousVolumeTitle;
    final message =
        _volumeSwipeMessage ??
        (title == null
            ? (next ? 'End of series' : 'Beginning of series')
            : 'Release to open $title');
    final coverPath = next
        ? widget.nextVolumeCover
        : widget.previousVolumeCover;
    final cover = _volumeSwipeMessage == null && title != null
        ? coverImageProvider(coverPath ?? '')
        : null;
    return Center(
      child: IgnorePointer(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.82,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (cover != null) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: SizedBox(
                    width: 150,
                    height: 215,
                    child: Image(
                      image: cover,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      errorBuilder: (context, error, stackTrace) => Image.asset(
                        'assets/images/NoCoverArt.png',
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0xED252525),
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: Colors.white24),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (cover == null) ...[
                        const Icon(
                          Icons.menu_book_rounded,
                          color: Colors.white,
                          size: 19,
                        ),
                        const SizedBox(width: 10),
                      ],
                      Flexible(
                        child: Text(
                          message,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _continuationFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (frame != null &&
        widget.stagedContinuation &&
        !_continuationFrameScheduled) {
      _continuationFrameScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.stagedContinuation && !_exiting) {
          widget.onContinuationReady?.call();
        }
      });
    }
    return child;
  }

  Widget _zoomablePage(int index, File file) {
    final openingIndex = direction == 'vertical' ? 0 : _currentPage;
    final ImageFrameBuilder? frameBuilder =
        widget.stagedContinuation && index == openingIndex
        ? _continuationFrame
        : null;
    final scale = _zoomScales.putIfAbsent(
      index,
      () => ValueNotifier<double>(1.0),
    );
    return ReaderPinchZoom(
      key: _zoomPageKeys.putIfAbsent(
        index,
        () => GlobalKey<ReaderPinchZoomState>(),
      ),
      scaleNotifier: scale,
      child: Platform.isLinux || index == 0
          ? Image.file(
              file,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              filterQuality: FilterQuality.high,
              frameBuilder: frameBuilder,
            )
          : ReaderPageImage(
              file: file,
              index: index,
              cache: _prefilter,
              zoomScale: scale,
              frameBuilder: frameBuilder,
            ),
    );
  }

  void _retryPage(int index) {
    setState(() => _failedPageLoads.remove(index));
    _loadPageFile(index, manual: true)
        .then((_) {
          if (!mounted) return;
          _precacheAround(index);
          if (_isStreaming) {
            final connection = context.read<ConnectionManager>();
            if (connection.status != ConnectionStatus.online) {
              unawaited(connection.validateStartup());
            }
          }
        })
        .catchError((Object _) {});
  }

  Widget _buildPageFailure(int index, ClassifiedError failure) {
    final message = switch (failure.kind) {
      AppErrorKind.unreachable =>
        'Could not reach Jellyfin. This page is not cached',
      AppErrorKind.connectionTimeout ||
      AppErrorKind.timeout => 'Page request timed out',
      AppErrorKind.httpResponse => switch (failure.httpStatus) {
        401 || 403 => 'Jellyfin denied access to this page',
        404 => 'Page not found on Jellyfin',
        _ => 'Jellyfin could not serve this page',
      },
      AppErrorKind.storage => 'Could not access page storage',
      AppErrorKind.invalidData => 'Could not read this CBZ page',
      AppErrorKind.certificate => 'Could not verify Jellyfin’s certificate',
      AppErrorKind.network => 'Could not load this page from Jellyfin',
      _ => 'Could not load this page',
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () => _retryPage(index),
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
              style: TextButton.styleFrom(foregroundColor: Colors.white),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPage(int index) {
    // Bypass FutureBuilder when a local or retained file is already present.
    final retained = _pageCache[index];
    if (retained != null && retained.existsSync()) {
      return _zoomablePage(index, retained);
    }
    if (!_isStreaming && index < pages.length) {
      final local = File(pages[index]);
      if (local.existsSync()) {
        return _zoomablePage(index, local);
      }
    }
    final failure = _failedPageLoads[index];
    if (failure != null && !_canRecoverPage(index, failure)) {
      return _buildPageFailure(index, classifyError(failure.error));
    }
    final future = _loadPageFile(index);
    return FutureBuilder<File>(
      key: ObjectKey(future),
      future: future,
      builder: (context, snapshot) {
        if (snapshot.hasData) {
          return _zoomablePage(index, snapshot.data!);
        }
        if (snapshot.hasError) {
          return _buildPageFailure(index, classifyError(snapshot.error));
        }
        return const Center(child: CircularProgressIndicator());
      },
    );
  }

  Widget _buildPager(bool isRtl) {
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.depth != 0) return false;
        if (n is ScrollStartNotification) {
          _pagerScrolling = true;
          if (n.dragDetails != null) _cancelTapAnimation();
        } else if (n is ScrollEndNotification) {
          _pagerScrolling = false;
        }
        _updatePrefilterPause();
        return false;
      },
      child: PageView.builder(
        reverse: isRtl,
        itemCount: pageNums,
        controller: _pageController,
        scrollBehavior: _ReaderScrollBehavior(() => _volumeSwipeDelta != 0),
        physics: _zoomScrollLocked
            ? const NeverScrollableScrollPhysics()
            : null,
        itemBuilder: (context, index) => _buildPage(index),
        onPageChanged: (index) {
          // Slider/tap navigation away from a magnified page must not leave
          // the newly displayed page permanently locked against swiping.
          if ((_readerTouches.isEmpty || _edgePageTurnPending) &&
              _activeZoomPage != null &&
              _activeZoomPage != index) {
            _zoomState(_activeZoomPage)?.reset();
            _activeZoomPage = null;
            _edgePageTurnPending = false;
            // Hold the lock if the boundary-swipe finger is still down.
            _zoomScrollLocked = _readerTouches.isNotEmpty;
          }
          if (index != _currentPage) {
            _prefilterStep = index > _currentPage ? 1 : -1;
            _prefilterHasNavigated = true;
          }
          setState(() => _currentPage = index);
          // Record navigation before launching speculative page fetches.
          // The displayed page will be copied before its loader completes.
          ReaderPageCache.touch(
            volumeId: comicId,
            pageCount: pageNums,
            currentPage: index,
          ).catchError((Object error) {
            logger.w('ReaderPageCache: could not save position: $error');
          });
          saveProgress(index);
          _precacheAround(index);
        },
      ),
    );
  }

  Widget _buildVertical() {
    return SingleChildScrollView(
      controller: _verticalScrollController,
      physics: _zoomScrollLocked ? const NeverScrollableScrollPhysics() : null,
      child: Column(
        children: [
          for (int i = 0; i < pageNums; i++)
            KeyedSubtree(
              key: _verticalPageKeys.putIfAbsent(i, () => GlobalKey()),
              child: _buildPage(i),
            ),
        ],
      ),
    );
  }

  void _toggleOverlay({bool fromGesture = false}) {
    if (fromGesture &&
        (_gestureHadMultitouch || _edgeTurnConsumed || _edgePageTurnPending)) {
      return;
    }
    if (Platform.isLinux) {
      _mouseOverlayTimer?.cancel();
      setState(() {
        _overlayPinned = !_overlayPinned;
        _showOverlay = _overlayPinned;
      });
    } else {
      setState(() => _showOverlay = !_showOverlay);
    }
  }

  void _onMouseHover(PointerHoverEvent event) {
    if (!Platform.isLinux ||
        event.kind != PointerDeviceKind.mouse ||
        _exiting ||
        _volumeSwipePending ||
        widget.stagedContinuation ||
        _overlayPinned) {
      return;
    }
    _mouseOverlayTimer?.cancel();
    if (!_showOverlay) setState(() => _showOverlay = true);
    _mouseOverlayTimer = Timer(const Duration(seconds: 1), _hideMouseOverlay);
  }

  void _hideMouseOverlay() {
    _mouseOverlayTimer?.cancel();
    if (mounted && _showOverlay && !_overlayPinned) {
      setState(() => _showOverlay = false);
    }
  }

  void _exit() {
    if (_exiting) return;
    _exiting = true;
    widget.onExitStarted?.call();
    unawaited(_finishExit());
  }

  Future<void> _finishExit() async {
    // Both toolbar Back and Android Back use the same active-volume target.
    try {
      await widget.onPrepareCoverReturn?.call();
    } catch (error) {
      logger.w('CbzReader: could not prepare return cover: $error');
    }
    if (!mounted) return;
    widget.skipReturnFade?.value = _currentPage == 0;
    Navigator.pop(context);
  }

  Widget _fade(Widget child) {
    return IgnorePointer(
      ignoring: !_showOverlay,
      child: AnimatedOpacity(
        opacity: _showOverlay ? 1 : 0,
        duration: const Duration(milliseconds: 200),
        child: child,
      ),
    );
  }

  Widget _buildTopBar() {
    final chapter = _chapterLabels[_currentPage];
    return Container(
      color: Colors.black.withValues(alpha: 0.85),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 76,
          child: Stack(
            children: [
              // Use the Collection header's 36dp band and 56dp side margins.
              // The Reader overlay remains 76dp tall, so page layout and the
              // existing overlay animation are otherwise unchanged.
              Positioned(
                top: 0,
                left: kToolbarHeight,
                right: kToolbarHeight,
                height: 36,
                child: Center(
                  child: AutoSizeText(
                    title,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    minFontSize: 10,
                    maxFontSize: 18,
                    stepGranularity: 0.5,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              if (chapter != null)
                Positioned(
                  top: 36,
                  left: kToolbarHeight,
                  right: kToolbarHeight,
                  height: 18,
                  child: Center(
                    child: Text(
                      chapter,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              // Keep the back button over the title, just like Collection.
              Positioned(
                top: 0,
                left: 0,
                height: 36,
                child: SizedBox(
                  width: kToolbarHeight,
                  child: IconButton(
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                    onPressed: _exit,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar(ColorScheme scheme, bool isRtl) {
    final int lastPage = pageNums > 1 ? pageNums - 1 : 1;

    return Container(
      color: Colors.black.withValues(alpha: 0.85),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Directionality(
              textDirection: isRtl ? TextDirection.rtl : TextDirection.ltr,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 6,
                  tickMarkShape: Platform.isLinux
                      ? SliderTickMarkShape.noTickMark
                      : null,
                  overlayShape: Platform.isLinux
                      ? SliderComponentShape.noOverlay
                      : null,
                  activeTrackColor: scheme.primary,
                  inactiveTrackColor: scheme.primary.withValues(alpha: 0.25),
                  thumbColor: scheme.primary,
                  overlayColor: scheme.primary.withValues(alpha: 0.15),
                ),
                child: Slider(
                  value: _currentPage.toDouble(),
                  autofocus: Platform.isLinux,
                  min: 0,
                  max: lastPage.toDouble(),
                  divisions: Platform.isLinux && pageNums > 1
                      ? pageNums - 1
                      : null,
                  onChanged: (v) => setState(() => _currentPage = v.round()),
                  onChangeEnd: (v) => _pageController?.jumpToPage(v.round()),
                ),
              ),
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 50,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '${_currentPage + 1} / $pageNums',
                      style: TextStyle(
                        color: scheme.onPrimaryContainer,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (_isStreaming)
                    Align(
                      alignment: Alignment.centerRight,
                      child: _buildDownloadButton(scheme),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      // The reader overlay is the only title bar. Avoid showing a temporary
      // Material AppBar with a different font size during initialization.
      if (widget.continuingVolume) {
        return PopScope(
          canPop: widget.stagedContinuation,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop && !widget.stagedContinuation) _exit();
          },
          child: const Scaffold(
            backgroundColor: Colors.black,
            body: Center(child: CircularProgressIndicator()),
          ),
        );
      }
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final bool isRtl = direction == 'rtl';
    final bool isVertical = direction == 'vertical';

    return PopScope(
      canPop: widget.stagedContinuation,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !widget.stagedContinuation) _exit();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: MouseRegion(
          onHover: _onMouseHover,
          onExit: (event) {
            if (Platform.isLinux && event.kind == PointerDeviceKind.mouse) {
              _hideMouseOverlay();
            }
          },
          child: Stack(
            children: [
              Positioned.fill(
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerSignal: Platform.isLinux && !isVertical
                      ? _onWheelScroll
                      : null,
                  onPointerDown: _readerPointerDown,
                  onPointerMove: _readerPointerMove,
                  onPointerUp: _readerPointerEnd,
                  onPointerCancel: (event) =>
                      _readerPointerEnd(event, cancelled: true),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: isVertical
                        ? (_) => _toggleOverlay(fromGesture: true)
                        : _handleTap,
                    child: isVertical ? _buildVertical() : _buildPager(isRtl),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: _fade(_buildTopBar()),
              ),
              if (!isVertical)
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: _fade(_buildBottomBar(scheme, isRtl)),
                ),
              if (_volumeSwipeDelta != 0 || _volumeSwipeMessage != null)
                Positioned.fill(child: _volumeSwipePill()),
            ],
          ),
        ),
      ),
    );
  }
}
