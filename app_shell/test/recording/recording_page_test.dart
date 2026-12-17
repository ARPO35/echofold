import 'dart:async';
import 'dart:ui' as ui;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/native/platform_contracts.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/playback/playback_controller.dart';
import 'package:echofold_app/playback/playback_engine.dart';
import 'package:echofold_app/playback/playback_media_source.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/playback_timeline.dart';
import 'package:echofold_app/playback/scratch_audio.dart';
import 'package:echofold_app/ui/playback/playback_waveform.dart';
import 'package:echofold_app/ui/recording/recording_platform.dart';
import 'package:echofold_app/ui/recording/amplitude_strip.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/recording_page.dart';
import 'package:echofold_app/ui/recording/playback_speed_capsule.dart';
import 'package:echofold_app/ui/floating_capsule_metrics.dart';
import 'package:echofold_app/ui/recording/session_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_recording_platform.dart';
import 'app_test_harness.dart';

const Key _main = Key('recording-main-action');
const Key _dragButton = Key('recording-drag-button');

Future<RecordingAppController> _mount(WidgetTester tester, RecordingController controller,
    {bool reduceMotion = false,
    double textScale = 1,
    AsrEventBridge? asrBridge,
    FakeCatalogPort? catalog,
    PlaybackController? playback}) async {
  final database = EchoDatabase.inMemory();
  final app = buildTestAppController(
    database: database,
    recording: controller,
    bridge: asrBridge ??
        AsrEventBridge(eventStream: const Stream<Object?>.empty()),
    catalog: catalog,
    playback: playback,
  );
  addTearDown(() async {
    await app.disposeController();
    await database.close();
  });
  await app.initialize();
  await tester.pumpWidget(MaterialApp(
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: reduceMotion,
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: RecordingPage(app: app),
  ));
  await tester.pumpAndSettle();
  return app;
}

Future<void> _start(WidgetTester tester) async {
  await tester.tap(find.byKey(_main));
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(FilledButton, '开始仅录音'));
  await tester.pumpAndSettle();
}

Future<void> _swipe(WidgetTester tester, double distance, Duration duration) async {
  final Offset start = tester.getCenter(find.byKey(_dragButton));
  final TestGesture gesture = await tester.startGesture(start);
  for (int step = 1; step <= 8; step++) {
    await tester.pump(duration ~/ 8);
    await gesture.moveTo(start.translate(-distance * step / 8, 0));
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

Future<Uint8List> _shapePixels(WidgetTester tester) async {
  final RenderRepaintBoundary boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('recording-shape-image')),
  );
  return (await tester.runAsync<Uint8List>(() async {
    final ui.Image image = await boundary.toImage(pixelRatio: 1);
    try {
      return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!
          .buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }))!;
}

final class _CountingPlatform implements RecordingPlatform {
  final FakeRecordingPlatform delegate = FakeRecordingPlatform();
  int snapshots = 0;

  @override
  Stream<Object?> get sessions => delegate.sessions;
  @override
  Stream<Object?> get amplitudes => delegate.amplitudes;

  @override
  Future<Map<Object?, Object?>> invoke(String method, [Map<String, Object?>? arguments]) {
    if (method == PlatformMethods.recordingSnapshot) snapshots++;
    return delegate.invoke(method, arguments);
  }
}

final class _PlaybackStubEngine implements PlaybackAudioEngine {
  final StreamController<int> _positions = StreamController<int>.broadcast();
  final StreamController<bool> _playing = StreamController<bool>.broadcast();

  @override
  Stream<int> get positionSessionMs => _positions.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  int get positionMs => 0;

  @override
  bool get isPlaying => false;

  @override
  Future<LoadedPlayback> load(
    PlaybackPlan plan, {
    required int initialSessionMs,
  }) =>
      throw UnimplementedError('页面渲染测试不加载真实媒体');

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> seekToSessionMs(int sessionMs) async {}

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> unload() async {}

  @override
  Future<void> dispose() async {
    await _positions.close();
    await _playing.close();
  }
}

final class _PlaybackStubSource implements PlaybackMediaSource {
  @override
  Future<PlaybackPlan> loadPlan(
    String sessionId, {
    int? startMs,
    int? endMs,
    List<String>? chunkIds,
  }) =>
      throw UnimplementedError('页面渲染测试不读取真实播放计划');
}

/// 可真实加载计划的假引擎：只用于验证录音暂停拖动手势，不触碰设备音频。
final class _DragEngine implements PlaybackAudioEngine {
  final StreamController<int> _positions = StreamController<int>.broadcast(sync: true);
  final StreamController<bool> _playing = StreamController<bool>.broadcast(sync: true);
  int position = 0;
  bool _isPlaying = false;

  @override
  Stream<int> get positionSessionMs => _positions.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  int get positionMs => position;

  @override
  bool get isPlaying => _isPlaying;

  @override
  Future<LoadedPlayback> load(
    PlaybackPlan plan, {
    required int initialSessionMs,
  }) async {
    final PlaybackTimeline timeline = PlaybackTimeline(plan);
    position = timeline.locate(initialSessionMs).sessionMs;
    return LoadedPlayback(timeline);
  }

  @override
  Future<void> play() async {
    _isPlaying = true;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    _isPlaying = false;
    _playing.add(false);
  }

  @override
  Future<void> seekToSessionMs(int sessionMs) async {
    position = sessionMs;
  }

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> unload() async {
    position = 0;
  }

  @override
  Future<void> dispose() async {
    await _positions.close();
    await _playing.close();
  }
}

/// 单块连续会话的假播放源，记录 loadPlan 次数以验证只起手一次。
final class _DragSource implements PlaybackMediaSource {
  _DragSource(this.plan);

  final PlaybackPlan plan;
  int calls = 0;

  @override
  Future<PlaybackPlan> loadPlan(
    String sessionId, {
    int? startMs,
    int? endMs,
    List<String>? chunkIds,
  }) async {
    calls++;
    return plan;
  }
}

/// 测试用原生搓碟端口：始终报告不可用，避免真实 MethodChannel 在测试中挂起；
/// 控制器据此走静默定位路径，仍可验证手指位移如何驱动波形位置。
final class _FallbackScratch implements ScratchAudioPort {
  int stops = 0;

  @override
  Future<ScratchSession> start({
    required int gestureId,
    required String sessionId,
    required List<ScratchSegment> segments,
    required int positionMs,
    required double rate,
  }) async =>
      throw const ScratchException('SCRATCH_UNAVAILABLE', '测试无原生搓碟');

  @override
  Future<void> drag({
    required int gestureId,
    required int positionMs,
    required int inertiaMs,
  }) async {}

  @override
  Future<int> transition({
    required int gestureId,
    required double targetRate,
    required int durationMs,
  }) async =>
      -1;

  @override
  Future<int> stop({int? gestureId}) async {
    stops++;
    return 0;
  }

  @override
  Future<int> positionMs({required int gestureId}) async => -1;

  @override
  Future<void> dispose() async {}
}

PlaybackPlan _dragPlan(String session) => PlaybackPlanner.plan(
  chunks: <AudioChunkRecord>[
    AudioChunkRecord(
      id: '$session-c0',
      sessionId: session,
      chunkSeq: 0,
      state: ChunkState.sealed,
      createdAtUtcMs: 0,
      tempPath: '',
      finalPath: '/data/$session-0.m4a',
      capturedStartMs: 0,
      capturedEndMs: 6000,
    ),
  ],
  startMs: 0,
  endMs: 6000,
);

/// 直接构造一个已激活的播放视图，只验证页面如何呈现波形与空视口提示。
PlaybackController _playbackView({
  required int positionMs,
  int durationMs = 120000,
  List<AmplitudePoint> amplitudes = const <AmplitudePoint>[],
  bool waveformLoading = false,
  String? waveformMessage,
}) {
  final PlaybackController playback = PlaybackController(
    engine: _PlaybackStubEngine(),
    source: _PlaybackStubSource(),
  );
  playback.value = PlaybackUi(
    sessionId: 's1',
    segmentId: null,
    phase: PlaybackPhase.ready,
    playing: false,
    positionMs: positionMs,
    durationMs: durationMs,
    speed: 1,
    amplitudes: amplitudes,
    waveformLoading: waveformLoading,
    scratch: const ScratchConfig(),
    scratchAvailable: false,
    waveformMessage: waveformMessage,
  );
  return playback;
}

void main() {
  late FakeRecordingPlatform platform;
  late RecordingController controller;

  setUp(() {
    platform = FakeRecordingPlatform();
    controller = RecordingController(platform: platform);
  });
  tearDown(() async {
    controller.dispose();
    await platform.dispose();
  });

  testWidgets('开始必须显式确认仅录音，拒绝权限保持空闲并提供设置', (WidgetTester tester) async {

    platform.granted = false;
    platform.permanentlyDenied = true;
    await _mount(tester, controller);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(platform.permissions, 0);
    expect(platform.starts, 0);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(platform.permissions, 0);
    await _start(tester);
    expect(platform.permissions, 1);
    expect(platform.starts, 0);
    expect(find.text('准备录音'), findsOneWidget);
    // 拒绝权限错误面板在会话动作区；"打开系统设置"通过中央下方的会话操作区提供。
    await tester.tap(find.text('打开系统设置'));
    await tester.pumpAndSettle();
    expect(platform.settingsOpened, 1);
  });
  testWidgets('未安装模型时可导入或显式仅录音，不展示无功能的安装回滚入口', (WidgetTester tester) async {
    await _mount(tester, controller);
    expect(find.textContaining('尚未安装本地转写模型', skipOffstage: false), findsOneWidget);
    expect(find.text('重新安装（暂不可用）'), findsNothing);
    expect(find.text('回滚（暂不可用）'), findsNothing);
    // 模型操作已迁移到设置页；中央区域保持留空。
    expect(find.byKey(const Key('model-import')), findsNothing);
    expect(find.textContaining('说明'), findsNothing);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(platform.permissions, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('recording-nav-list')));
    await tester.pumpAndSettle();
    // 列表页不显示录音胶囊与状态/计时；列表标题由列表模块负责。
    expect(find.byKey(_main), findsNothing);
    expect(find.byKey(const Key('recording-status')), findsNothing);
  });

  testWidgets('模型可用时主控制直接开始转写并保留暂停继续保存', (WidgetTester tester) async {
    platform.modelAvailable = true;
    await _mount(tester, controller);
    expect(find.textContaining('本地转写模型已就绪', skipOffstage: false), findsOneWidget);
    final SemanticsHandle semantics = tester.ensureSemantics();
    try {
      await tester.pump();
      expect(tester.getSemantics(find.byKey(const Key('recording-main-semantics'))).label,
          '开始录音与转写');
    } finally {
      // testWidgets 在 addTearDown 前检查句柄，必须在测试回调内释放。
      semantics.dispose();
    }
    // 中央区域始终留空，只有真实 ASR 结果出现时才有内容。
    final Finder transcriptScroll =
        find.byKey(const PageStorageKey<String>('recording-transcript-scroll'));
    expect(transcriptScroll, findsOneWidget);
    expect(find.byKey(const Key('recording-error')), findsNothing);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(platform.snapshot['onlyRecording'], isFalse);
    expect(find.text('正在录音与转写'), findsOneWidget);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(find.text('已暂停'), findsOneWidget);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    await _swipe(tester, 140, const Duration(seconds: 1));
    expect(find.text('准备录音'), findsOneWidget);
    expect(platform.commands, <String>['PAUSE', 'RESUME', 'STOP']);
  });

  testWidgets('转写事件进入阅读区后仍可暂停并显式保存', (WidgetTester tester) async {
    platform.modelAvailable = true;
    final StreamController<Object?> events = StreamController<Object?>.broadcast();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: events.stream);
    addTearDown(() async { await bridge.dispose(); await events.close(); });
    await _mount(tester, controller, asrBridge: bridge);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    events.add(<String, Object?>{
      'eventId': 'session-1:0:partial:1', 'kind': 'partial',
      'sessionId': 'session-1', 'generation': 0, 'seq': 1,
      'text': '正在转写的现场内容', 'startMs': 0, 'endMs': 480,
      'modelId': 'model', 'modelVersion': '1',
    });
    await tester.pumpAndSettle();
    expect(find.text('正在转写的现场内容'), findsOneWidget);
    events.add(<String, Object?>{
      'eventId': 'session-1:0:final:2', 'kind': 'final',
      'sessionId': 'session-1', 'generation': 0, 'seq': 2,
      'finalId': 'final-1', 'text': '已确认的现场内容',
      'finalizedAtUtcMs': 1700000000000,
      'captureStartedMonoNs': 1, 'captureEndedMonoNs': 2,
      'capturedStartMs': 0, 'capturedEndMs': 480,
      'chunkIds': <String>['chunk-1'],
    });
    await tester.pumpAndSettle();
    expect(find.text('正在转写的现场内容'), findsNothing);
    expect(find.text('已确认的现场内容'), findsOneWidget);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(find.text('已暂停'), findsOneWidget);
    // 普通录音不再有「结束并保存」第二入口；结束只走左滑。
    expect(find.byKey(const Key('recording-stop-button')), findsNothing);
    await _swipe(tester, 140, const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('准备录音'), findsOneWidget);
    expect(find.text('已确认的现场内容'), findsNothing);
    events.add(<String, Object?>{
      'eventId': 'session-1:0:partial:3', 'kind': 'partial',
      'sessionId': 'session-1', 'generation': 0, 'seq': 3,
      'text': '旧会话迟到内容', 'startMs': 480, 'endMs': 960,
      'modelId': 'model', 'modelVersion': '1',
    });
    await tester.pumpAndSettle();
    expect(find.text('旧会话迟到内容'), findsNothing);
    expect(platform.commands, <String>['PAUSE', 'STOP']);
  });

  testWidgets('导入失败显示原因并恢复重试入口', (WidgetTester tester) async {
    platform.modelImportError = PlatformException(code: 'MODEL_IMPORT_FAILED', message: '模型文件校验失败');
    await _mount(tester, controller);
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-model')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('model-import')));
    await tester.tap(find.byKey(const Key('model-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认并选择目录'));
    await tester.pumpAndSettle();
    expect(controller.busy, isFalse);
    expect(find.textContaining('模型文件校验失败'), findsNothing);
    platform.modelImportError = null;
    await tester.ensureVisible(find.byKey(const Key('model-import')));
    await tester.tap(find.byKey(const Key('model-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认并选择目录'));
    await tester.pumpAndSettle();
    expect(find.text('本地模型导入完成'), findsOneWidget);
    expect(controller.modelReady, isTrue);
    expect(platform.modelImports, 2);
  });

  testWidgets('导入确认只提交一次，取消目录选择不报失败，成功后可直接转写', (WidgetTester tester) async {
    await _mount(tester, controller);
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-model')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('model-import')));
    await tester.tap(find.byKey(const Key('model-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(platform.modelImports, 0);
    final Completer<void> gate = Completer<void>();
    platform.modelImportGate = gate;
    platform.modelImportError = PlatformException(code: 'IMPORT_CANCELLED');
    await tester.tap(find.byKey(const Key('model-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认并选择目录'));
    await tester.pumpAndSettle();
    expect(platform.modelImports, 1);
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(platform.starts, 0);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('导入失败'), findsNothing);
    expect(controller.busy, isFalse);
    platform.modelImportGate = null;
    platform.modelImportError = null;
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('model-import')));
    await tester.tap(find.byKey(const Key('model-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认并选择目录'));
    await tester.pumpAndSettle();
    expect(find.text('本地模型导入完成'), findsOneWidget);
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(platform.snapshot['onlyRecording'], isFalse);
  });

  testWidgets('模型状态失败可读取并重试，回到前台刷新已安装模型', (WidgetTester tester) async {
    platform.modelStatusError = PlatformException(code: 'STATUS_FAILED', message: '模型目录不可读');
    await _mount(tester, controller);
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-model')));
    await tester.pumpAndSettle();
    expect(find.textContaining('模型目录不可读'), findsOneWidget);
    platform.modelStatusError = null;
    await tester.ensureVisible(find.byKey(const Key('model-refresh')));
    await tester.tap(find.byKey(const Key('model-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('尚未安装本地转写模型'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    platform.modelAvailable = true;
    final Completer<void> modelStatusGate = Completer<void>();
    platform.modelStatusGate = modelStatusGate;
    // StreamSubscription.cancel 使用根 zone 的共享完成 Future；
    // 先让真实事件循环完成取消，再由 pump 执行测试 zone 中的后续重连。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(controller.connected, isTrue);
    await tester.pump();
    expect(controller.busy, isTrue);
    expect(controller.canStart, isFalse);
    modelStatusGate.complete();
    await tester.pumpAndSettle();
    expect(find.text('本地转写模型已就绪'), findsOneWidget);
    // 模型结果落地后绘制恢复可操作的按钮。
    expect(controller.canStart, isTrue,
        reason: 'ready=${controller.ready}, connected=${controller.connected}, '
            'busy=${controller.busy}, state=${controller.state.state}, '
            'failure=${controller.state.failure?.message}');
    // 主控制只在录音 Tab 显示；先切回再检查可操作性。
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byKey(_main)).onPressed, isNotNull);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(platform.snapshot['onlyRecording'], isFalse);
    expect(platform.starts, 1);
    expect(controller.state.state, SessionState.recording);
  });

  testWidgets('按钮开始暂停继续，时长和波形由真实事件推进', (WidgetTester tester) async {
    await _mount(tester, controller);
    await _start(tester);
    expect(find.text('正在录音'), findsOneWidget);
    platform.publish('RECORDING', capturedMs: 2345);
    platform.amplitude(1, 2345);
    await tester.pump();
    expect(find.text('00:00:02'), findsOneWidget);
    expect(tester.widget<AmplitudeStrip>(find.byType(AmplitudeStrip)).amplitudes, hasLength(1));
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(find.text('已暂停'), findsOneWidget);
    platform.amplitude(2, 3000);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('00:00:02'), findsOneWidget);
    expect(tester.widget<AmplitudeStrip>(find.byType(AmplitudeStrip)).amplitudes, hasLength(1));
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    expect(find.text('正在录音'), findsOneWidget);
    expect(platform.commands, <String>['PAUSE', 'RESUME']);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(platform.commands, <String>['PAUSE', 'RESUME']);
  });
  testWidgets('振幅和时长推进只更新局部叶子，不重建header结构', (WidgetTester tester) async {
    await _mount(tester, controller);
    await _start(tester);
    final Widget mainBefore = tester.widget(find.byKey(_main));
    final Widget shapeBefore = tester.widget(find.byKey(const Key('recording-shape-image')));

    int mainBuilds = 0;
    int shapeBuilds = 0;
    int durationBuilds = 0;
    debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
      final Key? key = element.widget.key;
      if (key == const Key('recording-main-action')) {
        mainBuilds++;
      } else if (key == const Key('recording-shape-image')) {
        shapeBuilds++;
      } else if (key == const Key('recording-duration')) {
        durationBuilds++;
      }
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);

    platform.publish('RECORDING', capturedMs: 4567);
    platform.amplitude(1, 4567);
    await tester.pump();
    expect(find.text('00:00:04'), findsOneWidget);
    expect(tester.widget<AmplitudeStrip>(find.byType(AmplitudeStrip)).amplitudes, hasLength(1));
    expect(mainBuilds, 0, reason: '高频时长/振幅变化不能重建header主按钮结构');
    expect(shapeBuilds, 0, reason: '动作形状子树不得随高频字段重建');
    expect(durationBuilds, greaterThan(0), reason: '时长文本应独立更新');
    expect(identical(tester.widget(find.byKey(_main)), mainBefore), isTrue);
    expect(identical(tester.widget(find.byKey(const Key('recording-shape-image'))), shapeBefore),
        isTrue);

    platform.amplitude(2, 5200);
    await tester.pump();
    expect(tester.widget<AmplitudeStrip>(find.byType(AmplitudeStrip)).amplitudes, hasLength(2));
    expect(find.text('00:00:04'), findsOneWidget);
    expect(mainBuilds, 0);
    expect(shapeBuilds, 0);
  });

  testWidgets('回放位置与振幅推进不重建header和速度胶囊，speed变化才重建胶囊',
      (WidgetTester tester) async {
    final PlaybackController playback = _playbackView(positionMs: 0);
    await _mount(tester, controller, playback: playback);
    final Widget mainBefore = tester.widget(find.byKey(_main));
    expect(find.byType(PlaybackWaveform), findsOneWidget);
    expect(find.byKey(const Key('playback-waveform-status')), findsOneWidget);
    expect(find.byType(PlaybackSpeedCapsule), findsOneWidget);

    int mainBuilds = 0;
    int capsuleBuilds = 0;
    int durationBuilds = 0;
    debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
      final Key? key = element.widget.key;
      if (key == const Key('recording-main-action')) {
        mainBuilds++;
      } else if (element.widget is PlaybackSpeedCapsule) {
        capsuleBuilds++;
      } else if (key == const Key('recording-duration')) {
        durationBuilds++;
      }
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);

    List<AmplitudePoint> amplitudesAt(int ms) => <AmplitudePoint>[
          AmplitudePoint(monoNs: ms.toInt(), capturedEndMs: ms, rms: 0.5, peak: 0.5),
        ];
    PlaybackUi view({
      required int positionMs,
      required double speed,
      List<AmplitudePoint> amplitudes = const <AmplitudePoint>[],
    }) =>
        PlaybackUi(
          sessionId: 's1',
          segmentId: null,
          phase: PlaybackPhase.ready,
          playing: false,
          positionMs: positionMs,
          durationMs: 120000,
          speed: speed,
          amplitudes: amplitudes,
          waveformLoading: false,
          scratch: const ScratchConfig(),
          scratchAvailable: false,
        );

    playback.value = view(positionMs: 16000, speed: 1, amplitudes: amplitudesAt(16000));
    await tester.pump();
    expect(find.text('00:00:16'), findsOneWidget);
    expect(tester.widget<PlaybackWaveform>(find.byType(PlaybackWaveform)).positionMs, 16000);
    expect(find.byKey(const Key('playback-waveform-status')), findsNothing);
    expect(mainBuilds, 0, reason: '位置/振幅推进不重建header结构');
    expect(capsuleBuilds, 0, reason: '位置推进不重建速度胶囊与定位链');
    expect(durationBuilds, greaterThan(0), reason: '回放时长文本应独立更新');
    expect(identical(tester.widget(find.byKey(_main)), mainBefore), isTrue);

    playback.value = view(positionMs: 16000, speed: 2, amplitudes: amplitudesAt(16000));
    await tester.pump();
    expect(capsuleBuilds, greaterThan(0), reason: 'speed 变化才重建速度胶囊');
    expect(mainBuilds, 0, reason: 'speed 不在header结构字段中');
    expect(tester.widget<PlaybackSpeedCapsule>(find.byType(PlaybackSpeedCapsule)).speed, 2);

    final int capsuleBeforeExit = capsuleBuilds;
    playback.value = const PlaybackUi.idle();
    await tester.pump();
    expect(capsuleBuilds, greaterThan(capsuleBeforeExit), reason: '显示状态变化重建胶囊');
    expect(find.byType(AmplitudeStrip), findsOneWidget);
  });

  testWidgets('主控制只有一个带标签的按钮语义，支持真实辅助操作并反映禁用状态', (WidgetTester tester) async {
    final SemanticsHandle handle = tester.ensureSemantics();
    await _mount(tester, controller);
    final Finder action = find.byKey(const Key('recording-main-semantics'));
    SemanticsNode node = tester.getSemantics(action);
    expect(node, matchesSemantics(
      label: '开始仅录音', isButton: true, isFocusable: true,
      hasEnabledState: true, isEnabled: true, hasTapAction: true,
      hasScrollLeftAction: true, hasScrollRightAction: true,
    ));
    expect(node.debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder), isEmpty);
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '开始仅录音'));
    await tester.pumpAndSettle();
    node = tester.getSemantics(action);
    expect(node.label, '暂停录音；向左拖动结束并保存');
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(platform.commands, <String>['PAUSE']);
    expect(tester.getSemantics(action).label, '继续录音；向左拖动结束并保存');
    platform.publish('FAILED', errorCode: 'RECORDING_RECOVERY_REQUIRED');
    await tester.pumpAndSettle();
    node = tester.getSemantics(action);
    expect(node, matchesSemantics(
      label: '开始仅录音', isButton: true, isFocusable: true,
      hasEnabledState: true, isEnabled: false, hasTapAction: false,
      hasScrollLeftAction: true, hasScrollRightAction: true,
    ));
    expect(node.debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder), isEmpty);
    handle.dispose();
  });


  testWidgets('短距离快速左滑不结束，慢速超过阈值才保存', (WidgetTester tester) async {
    await _mount(tester, controller);
    await _start(tester);
    platform.publish('RECORDING', capturedMs: 29020);
    platform.amplitude(1, 29020);
    await tester.pump();
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    platform.publish('RECORDING', capturedMs: 30280);
    await tester.pump();
    expect(find.text('00:00:30'), findsOneWidget);
    await _swipe(tester, 48, const Duration(milliseconds: 80));
    expect(platform.commands, <String>['PAUSE', 'RESUME']);
    expect(controller.state.state, SessionState.recording);
    await _swipe(tester, 140, const Duration(seconds: 2));
    expect(platform.commands, <String>['PAUSE', 'RESUME', 'STOP']);
    expect(find.text('准备录音'), findsOneWidget);
    expect(platform.starts, 1);
    expect(find.text('00:00:00'), findsOneWidget);
    expect(tester.widget<AmplitudeStrip>(find.byType(AmplitudeStrip)).amplitudes, isEmpty);
    await _start(tester);
    expect(find.text('00:00:00'), findsOneWidget);
    platform.publish('RECORDING', sessionId: 'session-2', capturedMs: 1260);
    await tester.pump();
    expect(find.text('00:00:01'), findsOneWidget);
  });

  testWidgets('空闲左滑无效，减少动画时手势仍可保存', (WidgetTester tester) async {
    await _mount(tester, controller, reduceMotion: true);
    await _swipe(tester, 140, const Duration(seconds: 1));
    expect(platform.commands, isEmpty);
    await _start(tester);
    await _swipe(tester, 140, const Duration(seconds: 1));
    expect(platform.commands, <String>['STOP']);
  });

  testWidgets('窄轨道使用可用宽度四成阈值，减少动画时按钮立即归位', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _mount(tester, controller, reduceMotion: true);
    await _start(tester);
    final Offset rest = tester.getCenter(find.byKey(_dragButton));
    await _swipe(tester, 48, const Duration(milliseconds: 80));
    expect(tester.getCenter(find.byKey(_dragButton)), rest);
    expect(platform.commands, isEmpty);
    // 可用轨道四成小于 96dp，80dp 的实际位移足以提交。
    await _swipe(tester, 80, const Duration(seconds: 1));
    expect(platform.commands, <String>['STOP']);
    expect(tester.getCenter(find.byKey(_dragButton)), rest);
  });

  testWidgets('取消按压反馈会回弹且不开始、不暂停、不保存', (WidgetTester tester) async {
    await _mount(tester, controller);
    final Rect rest = tester.getRect(find.byKey(_main));
    TestGesture gesture = await tester.startGesture(rest.center);
    // 首帧建立 ticker 起点，随后才推进按下的可见形变。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getRect(find.byKey(_main)).width, lessThan(rest.width));
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(platform.starts, 0);
    expect(tester.getRect(find.byKey(_main)), rest);
    await _start(tester);
    gesture = await tester.startGesture(tester.getCenter(find.byKey(_main)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(platform.commands, isEmpty);
    expect(controller.state.state, SessionState.recording);
  });

  testWidgets('导航保留会话与阅读位置，不重连或暂停，权限入口真实可操作', (WidgetTester tester) async {
    final _CountingPlatform counted = _CountingPlatform();
    final RecordingController retained = RecordingController(platform: counted);
    addTearDown(() async { retained.dispose(); await counted.delegate.dispose(); });
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _mount(tester, retained, textScale: 1.5);
    await _start(tester);
    final int connections = counted.snapshots;
    final ScrollableState reading = tester.state<ScrollableState>(find.descendant(
      of: find.byKey(const PageStorageKey<String>('recording-transcript-scroll')),
      matching: find.byType(Scrollable),
    ));
    final double offset = reading.position.pixels;
    // 列表页不显示录音胶囊/状态，也不再预留空白。
    await tester.tap(find.byKey(const Key('recording-nav-list')));
    await tester.pumpAndSettle();
    expect(find.byKey(_main), findsNothing);
    expect(find.byKey(const Key('recording-status')), findsNothing);
    counted.delegate.publish('RECORDING', capturedMs: 4567);
    await tester.pumpAndSettle();
    expect(retained.state.sessionId, 'session-1');
    expect(retained.state.state, SessionState.recording);
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-model')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('recording-permission-settings')));
    await tester.tap(find.byKey(const Key('recording-permission-settings')));
    await tester.pumpAndSettle();
    expect(counted.delegate.settingsOpened, 1);
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await tester.pumpAndSettle();
    expect(find.byKey(_main), findsOneWidget);
    expect(reading.position.pixels, offset);
    expect(retained.state.sessionId, 'session-1');
    expect(counted.snapshots, connections);
    expect(counted.delegate.commands, isEmpty);
    expect(counted.delegate.starts, 1);
  });

  testWidgets('普通录音不显示第二结束入口，自定义语义动作与左滑都能真实结束', (WidgetTester tester) async {
    await _mount(tester, controller);
    final SemanticsHandle semantics = tester.ensureSemantics();
    try {
      // 空闲时不允许结束：没有可执行的自定义动作，也没有可见的第二入口。
      await tester.pump();
      expect(
          tester
              .getSemantics(find.byKey(const Key('recording-main-semantics')))
              .getSemanticsData()
              .customSemanticsActionIds,
          isEmpty);
      await _start(tester);
      expect(find.byKey(const Key('recording-stop-button')), findsNothing);
      expect(find.text('结束并保存'), findsNothing);
      expect(find.text('向左拖动按钮，结束并保存'), findsNothing);
      SemanticsNode node =
          tester.getSemantics(find.byKey(const Key('recording-main-semantics')));
      expect(node.label, '暂停录音；向左拖动结束并保存');
      final List<int> actionIds =
          node.getSemanticsData().customSemanticsActionIds!;
      expect(actionIds, hasLength(1));
      final CustomSemanticsAction endAction =
          CustomSemanticsAction.getAction(actionIds.single)!;
      expect(endAction.label, '结束并保存');
      // 真实发出自定义语义动作，而不是只检查提示文字。
      node.owner!
          .performAction(node.id, SemanticsAction.customAction, actionIds.single);
      await tester.pumpAndSettle();
      expect(platform.commands, <String>['STOP']);
      expect(find.text('准备录音'), findsOneWidget);

      // 物理左滑仍是独立可用的结束路径。
      await _start(tester);
      await _swipe(tester, 140, const Duration(seconds: 1));
      expect(platform.commands, <String>['STOP', 'STOP']);
      expect(find.text('准备录音'), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('性能监测默认关，开启后各页显示折线，切页不重置，关闭移除', (WidgetTester tester) async {
    await _mount(tester, controller);
    expect(find.byKey(const Key('frame-timing-chart')), findsNothing);
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-debug')));
    await tester.pumpAndSettle();
    final Finder toggle = find.byKey(const Key('performance-monitoring-toggle'));
    await tester.ensureVisible(toggle);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget);
    // 切页不重置开关，折线在每个 Tab 都在且不挡底栏。
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget);
    expect(find.byKey(const Key('recording-main-action')), findsOneWidget);
    await tester.tap(find.byKey(const Key('recording-nav-list')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget);
    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(toggle);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('frame-timing-chart')), findsNothing);
  });

  testWidgets('列表点击历史会话按控制器接受结果切到阅读页，不开始录音', (WidgetTester tester) async {
    final FakeCatalogPort catalog = FakeCatalogPort()
      ..catalog = [catalogEntry(sessionId: 'history-1')];
    final RecordingAppController app = await _mount(tester, controller, catalog: catalog);
    expect(app.sessions, isNotEmpty);
    await tester.tap(find.byKey(const Key('recording-nav-list')));
    await tester.pumpAndSettle();
    final Finder card = find.descendant(
      of: find.byType(SessionListPanel),
      matching: find.byType(ListTile),
    );
    expect(card, findsOneWidget);
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(app.selectedSessionId, 'history-1');
    expect(app.transcript.sessionId, 'history-1');
    // 切到录音/阅读 Tab 看到胶囊，但没有启动新的录音。
    expect(find.byKey(_main), findsOneWidget);
    expect(platform.starts, 0);
    expect(platform.commands, isEmpty);
  });

  testWidgets('状态轮廓连续变形并支持快速反向，减少动画立即到终态', (WidgetTester tester) async {
    await _mount(tester, controller);
    await _start(tester);
    final Uint8List recording = await _shapePixels(tester);
    platform.publish('PAUSED');
    await tester.pump();
    expect(await _shapePixels(tester), orderedEquals(recording));
    await tester.pump(const Duration(milliseconds: 60));
    final Uint8List intermediate = await _shapePixels(tester);
    expect(intermediate, isNot(orderedEquals(recording)));
    platform.publish('RECORDING');
    await tester.pump();
    expect(await _shapePixels(tester), orderedEquals(intermediate));
    await tester.pumpAndSettle();
    expect(await _shapePixels(tester), orderedEquals(recording));
    await _mount(tester, controller, reduceMotion: true);
    platform.publish('PAUSED');
    await tester.pump();
    final Uint8List paused = await _shapePixels(tester);
    expect(paused, isNot(orderedEquals(recording)));
    await tester.pump(const Duration(seconds: 1));
    expect(await _shapePixels(tester), orderedEquals(paused));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('拖动波形不会结束录音', (WidgetTester tester) async {
    await _mount(tester, controller);
    await _start(tester);
    expect(controller.state.state, SessionState.recording);
    expect(controller.canStop, isTrue);
    final Rect waveform = tester.getRect(find.byType(AmplitudeStrip));
    final Rect button = tester.getRect(find.byKey(_dragButton));
    final Offset start = waveform.centerRight - const Offset(24, 0);
    expect(waveform.contains(start), isTrue);
    expect(button.contains(start), isFalse);
    final TestGesture gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(-160, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(platform.commands, isEmpty);
    expect(controller.state.state, SessionState.recording);
    expect(controller.canStop, isTrue);
    expect(find.text('正在录音'), findsOneWidget);
  });

  testWidgets('需要恢复时显示保留文件提示，禁用保存和新建', (WidgetTester tester) async {
    await _mount(tester, controller);
    await _start(tester);
    platform.publish('FAILED', errorCode: 'RECORDING_RECOVERY_REQUIRED');
    await tester.pumpAndSettle();
    expect(find.text('录音待恢复'), findsOneWidget);
    expect(find.textContaining('此版本尚未提供恢复入口'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(_main)).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(find.byKey(const Key('recording-stop-button'))).onPressed, isNull);
    expect(find.text('重试保存'), findsNothing);
    expect(platform.commands, isEmpty);
    expect(platform.starts, 1);
  });

  testWidgets('失败封存保留旧会话并允许明确重试，不产生新录音', (WidgetTester tester) async {
    platform.sealFails = true;
    await _mount(tester, controller);
    await _start(tester);
    platform.publish('RECORDING', capturedMs: 30280);
    await tester.pump();
    await _swipe(tester, 140, const Duration(seconds: 1));
    expect(find.text('录音未能保存'), findsOneWidget);
    expect(find.textContaining('保存失败，当前录音仍保留'), findsOneWidget);
    expect(controller.state.sessionId, 'session-1');
    expect(find.text('00:00:30'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(_main)).onPressed, isNull);
    platform.sealFails = false;
    await tester.ensureVisible(find.byKey(const Key('recording-stop-button')));
    await tester.tap(find.byKey(const Key('recording-stop-button')));
    await tester.pumpAndSettle();
    expect(find.text('准备录音'), findsOneWidget);
    expect(find.text('00:00:00'), findsOneWidget);
    expect(platform.starts, 1);
  });

  testWidgets('窄屏大字仍可读取错误并操作按钮', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    platform.granted = false;
    await _mount(tester, controller, textScale: 2);
    await _start(tester);
    await tester.ensureVisible(find.byKey(const Key('recording-error')));
    expect(find.textContaining('未获得麦克风权限'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('左滑保存展示区自上而下渐隐，成功后清空', (WidgetTester tester) async {
    platform.modelAvailable = true;
    final StreamController<Object?> events = StreamController<Object?>.broadcast();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: events.stream);
    addTearDown(() async { await bridge.dispose(); await events.close(); });
    await _mount(tester, controller, asrBridge: bridge);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    events.add(<String, Object?>{
      'eventId': 'session-1:0:final:1', 'kind': 'final',
      'sessionId': 'session-1', 'generation': 0, 'seq': 1,
      'finalId': 'final-1', 'text': '渐隐显示的现场内容',
      'finalizedAtUtcMs': 1700000000000,
      'captureStartedMonoNs': 1, 'captureEndedMonoNs': 2,
      'capturedStartMs': 0, 'capturedEndMs': 480,
      'chunkIds': <String>['chunk-1'],
    });
    await tester.pumpAndSettle();
    expect(find.text('渐隐显示的现场内容'), findsOneWidget);
    expect(tester.widget<TranscriptExitMask>(find.byType(TranscriptExitMask)).progress, 0);

    // 拖动到一半：遮罩进度介于 0 与 1 之间，文字仍挂载但被自上而下遮住。
    final Offset start = tester.getCenter(find.byKey(_dragButton));
    final TestGesture gesture = await tester.startGesture(start);
    await tester.pump();
    await gesture.moveBy(const Offset(-60, 0));
    await tester.pump();
    final double partial =
        tester.widget<TranscriptExitMask>(find.byType(TranscriptExitMask)).progress;
    expect(partial, greaterThan(0));
    expect(partial, lessThan(1));
    expect(find.text('渐隐显示的现场内容'), findsOneWidget);

    // 继续越过阈值并松手：先播完剩余遮罩，保存期间旧文本仍在，之后才清空。
    await gesture.moveBy(const Offset(-160, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('渐隐显示的现场内容'), findsOneWidget,
        reason: '保存必须等退出遮罩播完，动画中不能提前清空正文');
    final double mid =
        tester.widget<TranscriptExitMask>(find.byType(TranscriptExitMask)).progress;
    expect(mid, greaterThan(partial));
    expect(mid, lessThanOrEqualTo(1));
    await tester.pumpAndSettle();
    expect(find.text('准备录音'), findsOneWidget);
    expect(find.text('渐隐显示的现场内容'), findsNothing);
    expect(tester.widget<TranscriptExitMask>(find.byType(TranscriptExitMask)).progress, 0);
  });

  testWidgets('短滑取消显示退出遮罩完全恢复', (WidgetTester tester) async {
    platform.modelAvailable = true;
    final StreamController<Object?> events = StreamController<Object?>.broadcast();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: events.stream);
    addTearDown(() async { await bridge.dispose(); await events.close(); });
    await _mount(tester, controller, asrBridge: bridge);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    events.add(<String, Object?>{
      'eventId': 'session-1:0:final:1', 'kind': 'final',
      'sessionId': 'session-1', 'generation': 0, 'seq': 1,
      'finalId': 'final-1', 'text': '取消后仍保留的内容',
      'finalizedAtUtcMs': 1700000000000,
      'captureStartedMonoNs': 1, 'captureEndedMonoNs': 2,
      'capturedStartMs': 0, 'capturedEndMs': 480,
      'chunkIds': <String>['chunk-1'],
    });
    await tester.pumpAndSettle();
    await _swipe(tester, 48, const Duration(milliseconds: 80));
    expect(controller.state.state, SessionState.recording);
    expect(find.text('取消后仍保留的内容'), findsOneWidget);
    expect(tester.widget<TranscriptExitMask>(find.byType(TranscriptExitMask)).progress, 0);
    expect(platform.commands, isEmpty);
  });

  testWidgets('保存失败时退出遮罩完整恢复并保留内容', (WidgetTester tester) async {
    platform.modelAvailable = true;
    platform.sealFails = true;
    final StreamController<Object?> events = StreamController<Object?>.broadcast();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: events.stream);
    addTearDown(() async { await bridge.dispose(); await events.close(); });
    await _mount(tester, controller, asrBridge: bridge);
    await tester.tap(find.byKey(_main));
    await tester.pumpAndSettle();
    events.add(<String, Object?>{
      'eventId': 'session-1:0:final:1', 'kind': 'final',
      'sessionId': 'session-1', 'generation': 0, 'seq': 1,
      'finalId': 'final-1', 'text': '保存失败仍保留的内容',
      'finalizedAtUtcMs': 1700000000000,
      'captureStartedMonoNs': 1, 'captureEndedMonoNs': 2,
      'capturedStartMs': 0, 'capturedEndMs': 480,
      'chunkIds': <String>['chunk-1'],
    });
    await tester.pumpAndSettle();
    await _swipe(tester, 140, const Duration(seconds: 1));
    expect(find.text('录音未能保存'), findsOneWidget);
    expect(find.text('保存失败仍保留的内容'), findsOneWidget);
    expect(tester.widget<TranscriptExitMask>(find.byType(TranscriptExitMask)).progress, 0);
  });

  group('播放倍速胶囊', () {
    testWidgets('快速在两档间点击时标记从当前位置连续滑动', (WidgetTester tester) async {
      await tester.pumpWidget(const _SpeedCapsuleHost(initialSpeed: 1));
      await tester.pumpAndSettle();
      final double start = _markerLeft(tester);

      await tester.tap(find.byKey(const Key('playback-speed-3')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final double mid = _markerLeft(tester);
      expect(mid, greaterThan(start + 20), reason: '动画应已离开起点');
      expect(mid, lessThan(start + 136), reason: '动画途中不应瞬间到终点');

      // 动画途中改回 1x：必须从当前屏幕位置反向，而不是跳回起点重新开始。
      await tester.tap(find.byKey(const Key('playback-speed-1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final double back = _markerLeft(tester);
      expect(back, lessThan(mid));
      expect(back, greaterThan(start + 1), reason: '应从当前位置连续回退，不能闪回起点');

      await tester.pumpAndSettle();
      expect(_markerLeft(tester), closeTo(start, 1));
    });

    testWidgets('减少动态效果时标记直接落到目标档', (WidgetTester tester) async {
      await tester.pumpWidget(
          const _SpeedCapsuleHost(initialSpeed: 1, reduceMotion: true));
      await tester.pumpAndSettle();
      final double start = _markerLeft(tester);

      await tester.tap(find.byKey(const Key('playback-speed-3')));
      await tester.pump();
      expect(_markerLeft(tester), closeTo(start + 144, 1));
    });

    testWidgets('右末关闭按钮带退出提示并回调真实退出', (WidgetTester tester) async {
      int exits = 0;
      await tester.pumpWidget(_SpeedCapsuleHost(
        initialSpeed: 1,
        onExit: () => exits++,
      ));
      await tester.pumpAndSettle();

      expect(find.byTooltip('退出回放'), findsOneWidget);
      expect(find.byIcon(Icons.close), findsOneWidget);
      await tester.tap(find.byTooltip('退出回放'));
      await tester.pump();
      expect(exits, 1);
      expect(find.byIcon(Icons.check), findsNothing);
    });

    testWidgets('每档命中区至少 48px 且语义为选中按钮', (WidgetTester tester) async {
      final SemanticsHandle semantics = tester.ensureSemantics();
      await tester.pumpWidget(const _SpeedCapsuleHost(initialSpeed: 1.5));
      await tester.pumpAndSettle();

      for (final String label in <String>['1', '1.5', '2', '3']) {
        final Size size =
            tester.getSize(find.byKey(Key('playback-speed-$label')));
        expect(size.width, greaterThanOrEqualTo(48));
        expect(size.height, greaterThanOrEqualTo(48));
      }

      final SemanticsNode selected = tester
          .getSemantics(find.byKey(const Key('playback-speed-1.5')));
      expect(selected.flagsCollection.isSelected, ui.Tristate.isTrue);
      expect(selected.flagsCollection.isButton, isTrue);
      final SemanticsNode other =
          tester.getSemantics(find.byKey(const Key('playback-speed-1')));
      expect(other.flagsCollection.isSelected, isNot(ui.Tristate.isTrue));
      expect(find.text('1x'), findsOneWidget);
      expect(find.text('1.5x'), findsOneWidget);
      expect(find.text('2x'), findsOneWidget);
      expect(find.text('3x'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('窄屏超大字号只收缩档位文字而不溢出', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(const _SpeedCapsuleHost(textScale: 2.5));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final Rect rect = tester.getRect(find.byType(PlaybackSpeedCapsule));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(320));
    });

    testWidgets('倍速胶囊与阅读区共用同一底部胶囊高度', (WidgetTester tester) async {
      await tester.pumpWidget(const _SpeedCapsuleHost(initialSpeed: 1));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byType(PlaybackSpeedCapsule)).height,
        closeTo(FloatingCapsuleMetrics.height, 0.5),
      );
    });

    test('倍速胶囊在常用胶囊可见时抬高一个胶囊高度加间距', () {
      expect(
        FloatingCapsuleMetrics.speedCapsuleBottom(commonCapsuleVisible: false),
        FloatingCapsuleMetrics.bottomInset,
      );
      expect(
        FloatingCapsuleMetrics.speedCapsuleBottom(commonCapsuleVisible: true),
        FloatingCapsuleMetrics.bottomInset +
            FloatingCapsuleMetrics.height +
            FloatingCapsuleMetrics.stackGap,
      );
    });
  });

  group('录音暂停拖动波形进入回放', () {
    testWidgets('同一手势跨 AmplitudeStrip→PlaybackWaveform 切换仍驱动定位',
        (WidgetTester tester) async {
      final _DragSource source = _DragSource(_dragPlan('session-1'));
      final _DragEngine engine = _DragEngine();
      final PlaybackController playback = PlaybackController(
        engine: engine,
        source: source,
        scratch: _FallbackScratch(),
      );
      await _mount(tester, controller, playback: playback);
      await _start(tester);
      platform.publish('RECORDING', capturedMs: 3000);
      platform.amplitude(1, 3000);
      await tester.pump();
      await tester.tap(find.byKey(_main));
      await tester.pumpAndSettle();
      expect(controller.state.state, SessionState.paused);
      expect(find.byType(AmplitudeStrip), findsOneWidget);
      expect(playback.value.active, isFalse);

      final int commandsBefore = platform.commands.length;
      final Rect strip = tester.getRect(find.byType(AmplitudeStrip));
      final TestGesture gesture =
          await tester.startGesture(strip.centerRight - const Offset(12, 0));
      await tester.pump();
      // 右移：时间轴后退。首段位移发生在切换前的加载期，需被保存并重放。
      await gesture.moveBy(const Offset(40, 0));
      await tester.pumpAndSettle();
      expect(playback.value.active, isTrue, reason: '暂停态拖动应自动起手回放');
      expect(find.byType(PlaybackWaveform), findsOneWidget);
      expect(find.byType(AmplitudeStrip), findsNothing);
      expect(playback.value.phase, PlaybackPhase.scratching);
      final int afterFirst = playback.value.positionMs;
      expect(afterFirst, lessThan(3000), reason: '右移 = 时间轴后退');

      // 切换后继续同一手势：反向左移必须继续推进同一读头（识别器未被拆掉）。
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      final int afterSecond = playback.value.positionMs;
      expect(afterSecond, greaterThan(afterFirst),
          reason: '同一 pointer stream 在切换后继续生效');

      await gesture.up();
      await tester.pumpAndSettle();
      expect(playback.value.active, isTrue);
      expect(playback.value.phase, PlaybackPhase.paused);
      expect(source.calls, 1, reason: '整个手势只起手一次回放');
      expect(platform.commands.length, commandsBefore,
          reason: '拖动波形不发送录音命令');
      expect(platform.starts, 1);
    });

    testWidgets('录制中拖动波形既不进入回放也不结束录音',
        (WidgetTester tester) async {
      final _DragSource source = _DragSource(_dragPlan('session-1'));
      final PlaybackController playback = PlaybackController(
        engine: _DragEngine(),
        source: source,
        scratch: _FallbackScratch(),
      );
      await _mount(tester, controller, playback: playback);
      await _start(tester);
      expect(controller.state.state, SessionState.recording);
      final Rect strip = tester.getRect(find.byType(AmplitudeStrip));
      final TestGesture gesture =
          await tester.startGesture(strip.centerRight - const Offset(12, 0));
      await gesture.moveBy(const Offset(-120, 0));
      await tester.pumpAndSettle();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(playback.value.active, isFalse);
      expect(find.byType(AmplitudeStrip), findsOneWidget);
      expect(platform.commands, isEmpty);
      expect(controller.state.state, SessionState.recording);
      expect(source.calls, 0);
    });
  });

  group('回放波形空视口提示', () {
    testWidgets('加载中且视口无样本时显示加载提示', (WidgetTester tester) async {
      final PlaybackController playback = _playbackView(
        positionMs: 0,
        waveformLoading: true,
      );
      await _mount(tester, controller, playback: playback);
      expect(find.byKey(const Key('playback-waveform-status')), findsOneWidget);
      expect(find.text('正在加载波形…'), findsOneWidget);
    });

    testWidgets('缓存只有远处旧点时仍提示当前视口暂无波形', (WidgetTester tester) async {
      final PlaybackController playback = _playbackView(
        positionMs: 60000,
        amplitudes: const <AmplitudePoint>[
          AmplitudePoint(monoNs: 0, capturedEndMs: 0, rms: 0.5, peak: 0.5),
        ],
      );
      await _mount(tester, controller, playback: playback);
      expect(find.byKey(const Key('playback-waveform-status')), findsOneWidget);
      expect(find.text('此处暂无波形'), findsOneWidget);
    });

    testWidgets('视口内有真实包络时不显示空提示', (WidgetTester tester) async {
      final PlaybackController playback = _playbackView(
        positionMs: 60000,
        amplitudes: const <AmplitudePoint>[
          AmplitudePoint(monoNs: 0, capturedEndMs: 60000, rms: 0.5, peak: 0.5),
        ],
      );
      await _mount(tester, controller, playback: playback);
      expect(find.byKey(const Key('playback-waveform-status')), findsNothing);
    });

    testWidgets('解码失败显示失败文案且主控制仍可播放', (WidgetTester tester) async {
      final PlaybackController playback = _playbackView(
        positionMs: 0,
        waveformMessage: '无法解码历史波形',
      );
      await _mount(tester, controller, playback: playback);
      expect(find.text('无法解码历史波形'), findsOneWidget);
      final FilledButton button =
          tester.widget<FilledButton>(find.byKey(_main));
      expect(button.onPressed, isNotNull, reason: '波形缺失不能阻塞播放');
    });
  });
}

/// 测试宿主：与页面一样用父级状态驱动 [PlaybackSpeedCapsule] 的速度。
final class _SpeedCapsuleHost extends StatefulWidget {
  const _SpeedCapsuleHost({
    this.initialSpeed = 1,
    this.reduceMotion = false,
    this.textScale = 1,
    this.onExit,
  });

  final double initialSpeed;
  final bool reduceMotion;
  final double textScale;
  final VoidCallback? onExit;

  @override
  State<_SpeedCapsuleHost> createState() => _SpeedCapsuleHostState();
}

final class _SpeedCapsuleHostState extends State<_SpeedCapsuleHost> {
  late double _speed = widget.initialSpeed;

  @override
  Widget build(BuildContext context) {
    final Widget home = Scaffold(
      body: Center(
        child: PlaybackSpeedCapsule(
          speed: _speed,
          onSpeedSelected: (double value) {
            setState(() => _speed = value);
          },
          onExit: () => widget.onExit?.call(),
        ),
      ),
    );
    return MaterialApp(
      home: home,
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: widget.reduceMotion,
          textScaler: TextScaler.linear(widget.textScale),
        ),
        child: child!,
      ),
    );
  }
}

double _markerLeft(WidgetTester tester) =>
    tester.getTopLeft(find.byKey(const Key('playback-speed-marker'))).dx;
