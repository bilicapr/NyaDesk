import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';

import '../../native/channel_port.dart';

class RemoteViewport extends StatelessWidget {
  const RemoteViewport({
    super.key,
    required this.isIOS,
    required this.sessionId,
  });

  final bool isIOS;
  final String sessionId;
  static final _gestures = <Factory<OneSequenceGestureRecognizer>>{
    Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new),
  };

  @override
  Widget build(BuildContext context) {
    if (isIOS) {
      return UiKitView(
        viewType: ChannelPort.remoteSurface,
        gestureRecognizers: _gestures,
        layoutDirection: Directionality.of(context),
      );
    }
    return PlatformViewLink(
      viewType: ChannelPort.remoteSurface,
      surfaceFactory: (context, controller) => AndroidViewSurface(
        controller: controller as AndroidViewController,
        hitTestBehavior: PlatformViewHitTestBehavior.opaque,
        gestureRecognizers: _gestures,
      ),
      onCreatePlatformView: (params) {
        // MediaCodec renders to a SurfaceView, which must be composed natively.
        return PlatformViewsService.initExpensiveAndroidView(
            id: params.id,
            viewType: params.viewType,
            layoutDirection: Directionality.of(context),
            creationParams: {'sessionId': sessionId},
            creationParamsCodec: const StandardMessageCodec(),
            onFocus: () => params.onFocusChanged(true),
          )
          ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
          ..create();
      },
    );
  }
}
