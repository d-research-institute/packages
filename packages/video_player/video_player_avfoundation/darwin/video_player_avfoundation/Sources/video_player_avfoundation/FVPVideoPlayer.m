// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#import "./include/video_player_avfoundation/FVPVideoPlayer.h"
#import "./include/video_player_avfoundation/FVPVideoPlayer_Internal.h"

#import <GLKit/GLKit.h>

#if TARGET_OS_IOS
#import <AVFoundation/AVAudioSession.h>
#import <AVKit/AVKit.h>
#import <MediaPlayer/MediaPlayer.h>
#endif

#import "./include/video_player_avfoundation/AVAssetTrackUtils.h"

#if TARGET_OS_IOS
@interface FVPVideoPlayer () <AVPictureInPictureControllerDelegate>
@end
#endif

static void *timeRangeContext = &timeRangeContext;
static void *statusContext = &statusContext;
static void *playbackLikelyToKeepUpContext = &playbackLikelyToKeepUpContext;
static void *rateContext = &rateContext;

/// Registers KVO observers on 'object' for each entry in 'observations', which must be a
/// dictionary mapping KVO keys to NSValue-wrapped context pointers.
///
/// This does not call any methods on 'observer', so is safe to call from 'observer's init.
static void FVPRegisterKeyValueObservers(NSObject *observer,
                                         NSDictionary<NSString *, NSValue *> *observations,
                                         NSObject *target) {
  // It is important not to use NSKeyValueObservingOptionInitial here, because that will cause
  // synchronous calls to 'observer', violating the requirement that this method does not call its
  // methods. If there are use cases for specific pieces of initial state, those should be handled
  // explicitly by the caller, rather than by adding initial-state KVO notifications here.
  for (NSString *key in observations) {
    [target addObserver:observer
             forKeyPath:key
                options:NSKeyValueObservingOptionNew
                context:observations[key].pointerValue];
  }
}

/// Registers KVO observers on 'object' for each entry in 'observations', which must be a
/// dictionary mapping KVO keys to NSValue-wrapped context pointers.
///
/// This should only be called to balance calls to FVPRegisterKeyValueObservers, as it is an
/// error to try to remove observers that are not currently set.
///
/// This does not call any methods on 'observer', so is safe to call from 'observer's dealloc.
static void FVPRemoveKeyValueObservers(NSObject *observer,
                                       NSDictionary<NSString *, NSValue *> *observations,
                                       NSObject *target) {
  for (NSString *key in observations) {
    [target removeObserver:observer forKeyPath:key];
  }
}

/// Returns a mapping of KVO keys to NSValue-wrapped observer context pointers for observations that
/// should be set for AVPlayer instances.
static NSDictionary<NSString *, NSValue *> *FVPGetPlayerObservations(void) {
  return @{
    @"rate" : [NSValue valueWithPointer:rateContext],
  };
}

/// Returns a mapping of KVO keys to NSValue-wrapped observer context pointers for observations that
/// should be set for AVPlayerItem instances.
static NSDictionary<NSString *, NSValue *> *FVPGetPlayerItemObservations(void) {
  return @{
    @"loadedTimeRanges" : [NSValue valueWithPointer:timeRangeContext],
    @"status" : [NSValue valueWithPointer:statusContext],
    @"playbackLikelyToKeepUp" : [NSValue valueWithPointer:playbackLikelyToKeepUpContext],
  };
}

@implementation FVPVideoPlayer {
  // Whether or not player and player item listeners have ever been registered.
  BOOL _listenersRegistered;
  // Token for periodic time observer (for background position updates).
  id _timeObserverToken;
  // Whether the current item was set via replacePlayerItem: and has not become ready yet. While
  // set, the next ready-to-play status is reported as "dataSourceReplaced" instead of
  // "initialized".
  BOOL _pendingDataSourceReplacement;
#if TARGET_OS_IOS
  // The controller driving Picture in Picture, created lazily from pictureInPictureLayer.
  AVPictureInPictureController *_pictureInPictureController;
  // Whether Picture in Picture should start automatically when the app enters the background.
  BOOL _pictureInPictureAutoEnterEnabled;
  // Whether the user asked to return to the app from the Picture in Picture window and the
  // session has not finished stopping yet.
  BOOL _isRestoringFromPictureInPicture;
  // Whether playback was already resumed once during the current restore (see the rate observer).
  BOOL _didResumeDuringPictureInPictureRestore;
  // Whether RemoteCommandCenter has been configured.
  BOOL _isRemoteCommandCenterConfigured;
  // Current metadata for Now Playing Info.
  NSDictionary *_currentMetadata;
  // Whether this is a live stream.
  BOOL _isLiveStream;
  // Whether app lifecycle notifications have been registered.
  BOOL _lifecycleNotificationsRegistered;
  // Whether video was playing before going to background.
  BOOL _wasPlayingBeforeBackground;
#endif
}

- (instancetype)initWithPlayerItem:(AVPlayerItem *)item
                         avFactory:(id<FVPAVFactory>)avFactory
                      viewProvider:(NSObject<FVPViewProvider> *)viewProvider {
  self = [super init];
  NSAssert(self, @"super init cannot be nil");

  _viewProvider = viewProvider;

  [self configurePlayerItem:item];

  _player = [avFactory playerWithPlayerItem:item];
  _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;

#if TARGET_OS_IOS
  // Allow background playback - prevent display sleep from stopping audio
  if (@available(iOS 12.0, *)) {
    _player.preventsDisplaySleepDuringVideoPlayback = NO;
  }

  // Disable automatic stalling to allow background playback to continue
  if (@available(iOS 10.0, *)) {
    _player.automaticallyWaitsToMinimizeStalling = NO;
  }

  // Ask the system to keep playing video in the background (for example while the screen is
  // locked) even when the player is still attached to its layer. While waiting to see whether
  // Picture in Picture starts, the layer stays attached for a short grace period; with the default
  // policy, playback stopped right after that period when the screen was locked.
  if (@available(iOS 15.0, *)) {
    _player.audiovisualBackgroundPlaybackPolicy =
        AVPlayerAudiovisualBackgroundPlaybackPolicyContinuesIfPossible;
  }

  // NOTE: Audio session is NOT configured here to avoid showing RemoteCommandCenter at app startup.
  // Audio session will be configured in setupAudioSessionForPlayback when playback actually starts.
  // This prevents the audio session from being activated before the user initiates playback.
#endif

  // Configure output.
  NSDictionary *pixBuffAttributes = @{
    (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
    (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
  };
  _videoOutput = [avFactory videoOutputWithPixelBufferAttributes:pixBuffAttributes];

  return self;
}

+ (AVPlayerItem *)playerItemWithCreationOptions:(FVPCreationOptions *)options {
  NSDictionary<NSString *, NSString *> *headers = options.httpHeaders;
  NSDictionary<NSString *, id> *itemOptions =
      headers.count == 0 ? nil : @{@"AVURLAssetHTTPHeaderFieldsKey" : headers};
  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL URLWithString:options.uri]
                                          options:itemOptions];
  return [AVPlayerItem playerItemWithAsset:asset];
}

/// Applies per-item configuration (buffer limits and rotation handling) to an item that is about
/// to become this player's current item.
- (void)configurePlayerItem:(AVPlayerItem *)item {
  AVAsset *asset = [item asset];
  void (^assetCompletionHandler)(void) = ^{
    if ([asset statusOfValueForKey:@"tracks" error:nil] == AVKeyValueStatusLoaded) {
      NSArray *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
      if ([tracks count] > 0) {
        AVAssetTrack *videoTrack = tracks[0];
        void (^trackCompletionHandler)(void) = ^{
          if (self->_disposed) return;
          // Ignore results for an item that has since been replaced.
          if (self->_player && self->_player.currentItem != item) return;
          if ([videoTrack statusOfValueForKey:@"preferredTransform"
                                        error:nil] == AVKeyValueStatusLoaded) {
            // Rotate the video by using a videoComposition and the preferredTransform
            self->_preferredTransform = FVPGetStandardizedTransformForTrack(videoTrack);
            // Do not use video composition when it is not needed.
            if (CGAffineTransformIsIdentity(self->_preferredTransform)) {
              return;
            }
            // Note:
            // https://developer.apple.com/documentation/avfoundation/avplayeritem/1388818-videocomposition
            // Video composition can only be used with file-based media and is not supported for
            // use with media served using HTTP Live Streaming.
            AVMutableVideoComposition *videoComposition =
                [self getVideoCompositionWithTransform:self->_preferredTransform
                                             withAsset:asset
                                        withVideoTrack:videoTrack];
            item.videoComposition = videoComposition;
          }
        };
        [videoTrack loadValuesAsynchronouslyForKeys:@[ @"preferredTransform" ]
                                  completionHandler:trackCompletionHandler];
      }
    }
  };

  // 先読みバッファを30秒に制限（データ通信量削減・Android側と統一）
  if (@available(iOS 10.0, *)) {
    item.preferredForwardBufferDuration = 30.0;
  }

  [asset loadValuesAsynchronouslyForKeys:@[ @"tracks" ] completionHandler:assetCompletionHandler];
}

- (void)replacePlayerItem:(AVPlayerItem *)item {
  AVPlayerItem *oldItem = _player.currentItem;
  if (oldItem) {
    if (_listenersRegistered) {
      FVPRemoveKeyValueObservers(self, FVPGetPlayerItemObservations(), oldItem);
      [[NSNotificationCenter defaultCenter] removeObserver:self
                                                      name:AVPlayerItemDidPlayToEndTimeNotification
                                                    object:oldItem];
    }
    // An AVPlayerItemVideoOutput can only be attached to one item at a time.
    if ([oldItem.outputs containsObject:_videoOutput]) {
      [oldItem removeOutput:_videoOutput];
    }
  }

  [self configurePlayerItem:item];
  _preferredTransform = CGAffineTransformIdentity;
  _pendingDataSourceReplacement = YES;
  // The new item reports "dataSourceReplaced" (rather than "initialized") once it is ready, and
  // play/pause requests are re-applied at that point.
  _isInitialized = NO;

  // Keeping the same AVPlayer means anything bound to it (the AVPlayerLayer shown in a Picture in
  // Picture window, the remote command center handlers) keeps working across the switch.
  [_player replaceCurrentItemWithPlayerItem:item];
  NSLog(@"[VideoPlayer] Replaced current item, isPlaying: %@", _isPlaying ? @"YES" : @"NO");

  if (_listenersRegistered) {
    FVPRegisterKeyValueObservers(self, FVPGetPlayerItemObservations(), item);
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(itemDidPlayToEndTime:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification
                                               object:item];
    // In case the item is already ready (e.g. a cached asset), report it immediately.
    [self reportStatusForPlayerItem:item];
  }
}

- (void)dealloc {
  if (_listenersRegistered && !_disposed) {
    // If dispose was never called for some reason, remove observers to prevent crashes.
    FVPRemoveKeyValueObservers(self, FVPGetPlayerItemObservations(), _player.currentItem);
    FVPRemoveKeyValueObservers(self, FVPGetPlayerObservations(), _player);
  }
}

- (void)disposeWithError:(FlutterError *_Nullable *_Nonnull)error {
  // In some hot restart scenarios, dispose can be called twice, so no-op after the first time.
  if (_disposed) {
    return;
  }
  _disposed = YES;

#if TARGET_OS_IOS
  // Tear down Picture in Picture so that a window cannot outlive its player.
  if (_pictureInPictureController) {
    if (_pictureInPictureController.isPictureInPictureActive) {
      [_pictureInPictureController stopPictureInPicture];
    }
    _pictureInPictureController.delegate = nil;
    _pictureInPictureController = nil;
  }
  _isPictureInPictureActive = NO;
  _isPictureInPictureStarting = NO;

  // NOTE: Do NOT clean up remote command center here.
  // This allows the RemoteCommandCenter to persist between track changes.
  // The new player will take over the command handlers.
  // RemoteCommandCenter should only be cleaned up when explicitly requested
  // via clearNowPlayingMetadata.

  // Remove lifecycle notification observers
  if (_lifecycleNotificationsRegistered) {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:UIApplicationWillResignActiveNotification
                                                  object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:UIApplicationDidEnterBackgroundNotification
                                                  object:nil];
    [[NSNotificationCenter defaultCenter]
        removeObserver:self
                  name:UIApplicationWillEnterForegroundNotification
                object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:UIApplicationDidBecomeActiveNotification
                                                  object:nil];
    _lifecycleNotificationsRegistered = NO;
  }
#endif

  if (_listenersRegistered) {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    FVPRemoveKeyValueObservers(self, FVPGetPlayerItemObservations(), self.player.currentItem);
    FVPRemoveKeyValueObservers(self, FVPGetPlayerObservations(), self.player);

    // Remove periodic time observer
    if (_timeObserverToken) {
      [self.player removeTimeObserver:_timeObserverToken];
      _timeObserverToken = nil;
    }
  }

  [self.player replaceCurrentItemWithPlayerItem:nil];

  if (_onDisposed) {
    _onDisposed();
  }
  [self.eventListener videoPlayerWasDisposed];
}

- (void)setEventListener:(NSObject<FVPVideoEventListener> *)eventListener {
  _eventListener = eventListener;
  // The first time an event listener is set, set up video event listeners to relay status changes
  // changes to the event listener.
  if (eventListener && !_listenersRegistered) {
    AVPlayerItem *item = self.player.currentItem;
    // If the item is already ready to play, ensure that the intialized event is sent first.
    [self reportStatusForPlayerItem:item];
    // Set up all necessary observers to report video events.
    FVPRegisterKeyValueObservers(self, FVPGetPlayerItemObservations(), item);
    FVPRegisterKeyValueObservers(self, FVPGetPlayerObservations(), _player);
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(itemDidPlayToEndTime:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification
                                               object:item];

    // Add periodic time observer for background position updates.
    // This allows Dart side to receive position updates even when app is in background.
    __weak typeof(self) weakSelf = self;
    CMTime interval = CMTimeMake(1, 2);  // 500ms interval
    _timeObserverToken = [_player
        addPeriodicTimeObserverForInterval:interval
                                     queue:dispatch_get_main_queue()
                                usingBlock:^(CMTime time) {
                                  __strong typeof(weakSelf) strongSelf = weakSelf;
                                  if (!strongSelf || strongSelf->_disposed) return;

                                  // Only send position updates if the listener supports it
                                  // (optional method)
                                  if ([strongSelf.eventListener
                                          respondsToSelector:@selector
                                          (videoPlayerDidUpdatePosition:duration:isPlaying:)]) {
                                    int64_t position = FVPCMTimeToMillis(time);
                                    int64_t duration = strongSelf.duration;
                                    BOOL isPlaying = strongSelf->_isPlaying;
                                    [strongSelf.eventListener
                                        videoPlayerDidUpdatePosition:position
                                                            duration:duration
                                                           isPlaying:isPlaying];
                                  }
                                }];

    _listenersRegistered = YES;
  }
}

- (void)itemDidPlayToEndTime:(NSNotification *)notification {
  if (_isLooping) {
    AVPlayerItem *p = [notification object];
    [p seekToTime:kCMTimeZero completionHandler:nil];
  } else {
    [self.eventListener videoPlayerDidComplete];
  }
}

const int64_t TIME_UNSET = -9223372036854775807;

NS_INLINE int64_t FVPCMTimeToMillis(CMTime time) {
  // When CMTIME_IS_INDEFINITE return a value that matches TIME_UNSET from ExoPlayer2 on Android.
  // Fixes https://github.com/flutter/flutter/issues/48670
  if (CMTIME_IS_INDEFINITE(time)) return TIME_UNSET;
  if (time.timescale == 0) return 0;
  return time.value * 1000 / time.timescale;
}

NS_INLINE CGFloat radiansToDegrees(CGFloat radians) {
  // Input range [-pi, pi] or [-180, 180]
  CGFloat degrees = GLKMathRadiansToDegrees((float)radians);
  if (degrees < 0) {
    // Convert -90 to 270 and -180 to 180
    return degrees + 360;
  }
  // Output degrees in between [0, 360]
  return degrees;
};

- (AVMutableVideoComposition *)getVideoCompositionWithTransform:(CGAffineTransform)transform
                                                      withAsset:(AVAsset *)asset
                                                 withVideoTrack:(AVAssetTrack *)videoTrack {
  AVMutableVideoCompositionInstruction *instruction =
      [AVMutableVideoCompositionInstruction videoCompositionInstruction];
  instruction.timeRange = CMTimeRangeMake(kCMTimeZero, [asset duration]);
  AVMutableVideoCompositionLayerInstruction *layerInstruction =
      [AVMutableVideoCompositionLayerInstruction
          videoCompositionLayerInstructionWithAssetTrack:videoTrack];
  [layerInstruction setTransform:_preferredTransform atTime:kCMTimeZero];

  AVMutableVideoComposition *videoComposition = [AVMutableVideoComposition videoComposition];
  instruction.layerInstructions = @[ layerInstruction ];
  videoComposition.instructions = @[ instruction ];

  // If in portrait mode, switch the width and height of the video
  CGFloat width = videoTrack.naturalSize.width;
  CGFloat height = videoTrack.naturalSize.height;
  NSInteger rotationDegrees =
      (NSInteger)round(radiansToDegrees(atan2(_preferredTransform.b, _preferredTransform.a)));
  if (rotationDegrees == 90 || rotationDegrees == 270) {
    width = videoTrack.naturalSize.height;
    height = videoTrack.naturalSize.width;
  }
  videoComposition.renderSize = CGSizeMake(width, height);

  videoComposition.sourceTrackIDForFrameTiming = videoTrack.trackID;
  if (CMTIME_IS_VALID(videoTrack.minFrameDuration)) {
    videoComposition.frameDuration = videoTrack.minFrameDuration;
  } else {
    NSLog(@"Warning: videoTrack.minFrameDuration for input video is invalid, please report this to "
          @"https://github.com/flutter/flutter/issues with input video attached.");
    videoComposition.frameDuration = CMTimeMake(1, 30);
  }

  return videoComposition;
}

- (void)observeValueForKeyPath:(NSString *)path
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
  if (context == timeRangeContext) {
    NSMutableArray<NSArray<NSNumber *> *> *values = [[NSMutableArray alloc] init];
    for (NSValue *rangeValue in [object loadedTimeRanges]) {
      CMTimeRange range = [rangeValue CMTimeRangeValue];
      [values addObject:@[
        @(FVPCMTimeToMillis(range.start)),
        @(FVPCMTimeToMillis(range.duration)),
      ]];
    }
    [self.eventListener videoPlayerDidUpdateBufferRegions:values];
  } else if (context == statusContext) {
    AVPlayerItem *item = (AVPlayerItem *)object;
    [self reportStatusForPlayerItem:item];
  } else if (context == playbackLikelyToKeepUpContext) {
    [self updatePlayingState];
    if ([[_player currentItem] isPlaybackLikelyToKeepUp]) {
      [self.eventListener videoPlayerDidEndBuffering];
    } else {
      [self.eventListener videoPlayerDidStartBuffering];
    }
  } else if (context == rateContext) {
    // Important: Make sure to cast the object to AVPlayer when observing the rate property,
    // as it is not available in AVPlayerItem.
    AVPlayer *player = (AVPlayer *)object;
    NSLog(@"[VideoPlayer] Rate changed to: %f, isPlaying: %@", player.rate,
          _isPlaying ? @"YES" : @"NO");

#if TARGET_OS_IOS
    // While Picture in Picture is active, the system's Picture in Picture controls play and pause
    // the AVPlayer directly, bypassing play/pause and the remote command handlers. Treat such a
    // rate change as the user's intent: adopt it as the playing state and always tell Dart, even
    // in the background. Otherwise the next updatePlayingState (e.g. when buffering state
    // changes) would force the player back to the stale state, which makes the Picture in
    // Picture controls look unresponsive.
    //
    // A rate of 0 is not always the user's intent, though: automaticallyWaitsToMinimizeStalling
    // is NO, so a stall also drops the rate to 0, and so does replacing the current item. Those
    // must keep isPlaying as it is so that playback resumes once the item can play again.
    //
    // Nor is it while returning to the app from the Picture in Picture window: when the layer
    // that hosted the session is no longer on screen (the app replaced its player view while
    // Picture in Picture was active), the system pauses the player as the session stops. The
    // user asked to keep watching in the app, so keep isPlaying and resume: once shortly after
    // (the app has attached its new player view by then), and again when the session has
    // stopped.
    if (_isRestoringFromPictureInPicture && _isInitialized && _isPlaying && player.rate == 0) {
      NSLog(@"[VideoPlayer] Picture in Picture: rate dropped to 0 while returning to the app, "
            @"keeping isPlaying");
      if (!_didResumeDuringPictureInPictureRestore) {
        _didResumeDuringPictureInPictureRestore = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                         [weakSelf resumeAfterPictureInPictureRestoreIfNeeded];
                       });
      }
      return;
    }
    if (_isPictureInPictureActive && _isInitialized && !_pendingDataSourceReplacement) {
      BOOL nowPlaying = player.rate > 0;
      if (nowPlaying != _isPlaying) {
        AVPlayerItem *item = player.currentItem;
        BOOL looksLikeStall =
            !nowPlaying && (item == nil || item.status != AVPlayerItemStatusReadyToPlay ||
                            item.isPlaybackBufferEmpty || !item.isPlaybackLikelyToKeepUp);
        if (!looksLikeStall) {
          NSLog(@"[VideoPlayer] Picture in Picture: adopting rate change as playing state: %@",
                nowPlaying ? @"YES" : @"NO");
          _isPlaying = nowPlaying;
          if (_isRemoteCommandCenterConfigured) {
            [self updateNowPlayingInfo];
          }
          [self.eventListener videoPlayerDidSetPlaying:nowPlaying];
          return;
        }
        NSLog(@"[VideoPlayer] Picture in Picture: rate dropped to 0 by a stall, keeping isPlaying");
      }
    }
#endif

    // If rate becomes 0 while we think we're playing, check the reason
    if (player.rate == 0 && _isPlaying) {
      NSLog(@"[VideoPlayer] WARNING: Playback stopped while isPlaying=YES");

#if TARGET_OS_IOS
      // Check if we're in background - if so, don't notify Dart to prevent UI state changes
      // But DON'T force restart - respect user actions like removing headphones
      UIApplicationState appState = [UIApplication sharedApplication].applicationState;
      if (appState == UIApplicationStateBackground) {
        NSLog(@"[VideoPlayer] Rate changed to 0 in background - not notifying Dart");
        // Don't notify Dart - but also don't force restart
        // This keeps the UI in "playing" state but respects the actual stop
        return;
      }
#endif
    }

    [self.eventListener videoPlayerDidSetPlaying:(player.rate > 0)];
  }
}

- (void)reportStatusForPlayerItem:(AVPlayerItem *)item {
  NSAssert(self.eventListener,
           @"reportStatusForPlayerItem was called when the event listener was not set.");
  switch (item.status) {
    case AVPlayerItemStatusFailed:
      _pendingDataSourceReplacement = NO;
      [self sendFailedToLoadVideoEvent];
      break;
    case AVPlayerItemStatusUnknown:
      break;
    case AVPlayerItemStatusReadyToPlay:
      if (!_isInitialized) {
        [item addOutput:_videoOutput];
        if (_pendingDataSourceReplacement) {
          _pendingDataSourceReplacement = NO;
          [self reportDataSourceReplaced];
        } else {
          [self reportInitialized];
        }
        [self updatePlayingState];
#if TARGET_OS_IOS
        if (_isRemoteCommandCenterConfigured) {
          // Refresh duration/position shown on the lock screen for the current item.
          [self updateNowPlayingInfo];
        }
#endif
      }
      break;
  }
}

- (void)reportDataSourceReplaced {
  AVPlayerItem *currentItem = self.player.currentItem;
  NSAssert(currentItem.status == AVPlayerItemStatusReadyToPlay,
           @"reportDataSourceReplaced was called when the item wasn't ready to play.");
  _isInitialized = YES;
  if ([self.eventListener
          respondsToSelector:@selector(videoPlayerDidReplaceDataSourceWithDuration:size:)]) {
    [self.eventListener videoPlayerDidReplaceDataSourceWithDuration:self.duration
                                                               size:currentItem.presentationSize];
  }
}

- (void)updatePlayingState {
  if (!_isInitialized) {
    return;
  }
  if (_isPlaying) {
    // Calling play is the same as setting the rate to 1.0 (or to defaultRate depending on iOS
    // version) so last set playback speed must be set here if any instead.
    // https://github.com/flutter/flutter/issues/71264
    // https://github.com/flutter/flutter/issues/73643
    if (_targetPlaybackSpeed) {
      [self updateRate];
    } else {
      [_player play];
    }
  } else {
    [_player pause];
  }
}

/// Synchronizes the player's playback rate with targetPlaybackSpeed, constrained by the playback
/// rate capabilities of the player's current item.
- (void)updateRate {
  // See https://developer.apple.com/library/archive/qa/qa1772/_index.html for an explanation of
  // these checks.
  // If status is not AVPlayerItemStatusReadyToPlay then both canPlayFastForward
  // and canPlaySlowForward are always false and it is unknown whether video can
  // be played at these speeds, updatePlayingState will be called again when
  // status changes to AVPlayerItemStatusReadyToPlay.
  float speed = _targetPlaybackSpeed.floatValue;
  BOOL readyToPlay = _player.currentItem.status == AVPlayerItemStatusReadyToPlay;
  if (speed > 2.0 && !_player.currentItem.canPlayFastForward) {
    if (!readyToPlay) {
      return;
    }
    speed = 2.0;
  }
  if (speed < 1.0 && !_player.currentItem.canPlaySlowForward) {
    if (!readyToPlay) {
      return;
    }
    speed = 1.0;
  }
  _player.rate = speed;
}

- (void)sendFailedToLoadVideoEvent {
  // Prefer more detailed error information from tracks loading.
  NSError *error;
  if ([self.player.currentItem.asset statusOfValueForKey:@"tracks"
                                                   error:&error] != AVKeyValueStatusFailed) {
    error = self.player.currentItem.error;
  }
  __block NSMutableOrderedSet<NSString *> *details =
      [NSMutableOrderedSet orderedSetWithObject:@"Failed to load video"];
  void (^add)(NSString *) = ^(NSString *detail) {
    if (detail != nil) {
      [details addObject:detail];
    }
  };
  NSError *underlyingError = error.userInfo[NSUnderlyingErrorKey];
  add(error.localizedDescription);
  add(error.localizedFailureReason);
  add(underlyingError.localizedDescription);
  add(underlyingError.localizedFailureReason);
  NSString *message = [details.array componentsJoinedByString:@": "];
  [self.eventListener videoPlayerDidErrorWithMessage:message];
}

- (void)reportInitialized {
  AVPlayerItem *currentItem = self.player.currentItem;
  NSAssert(currentItem.status == AVPlayerItemStatusReadyToPlay,
           @"reportInitializedIfReadyToPlay was called when the item wasn't ready to play.");
  NSAssert(!_isInitialized, @"reportInitializedIfReadyToPlay should only be called once.");

  _isInitialized = YES;
  [self.eventListener videoPlayerDidInitializeWithDuration:self.duration
                                                      size:currentItem.presentationSize];
}

#pragma mark - FVPVideoPlayerInstanceApi

- (void)playWithError:(FlutterError *_Nullable *_Nonnull)error {
#if TARGET_OS_IOS
  // Set up audio session on play
  // This ensures other apps' audio is not interrupted until playback actually starts
  // NOTE: RemoteCommandCenter is NOT set up here - it will be configured when
  // setNowPlayingMetadata is called. This prevents splash videos from showing
  // in the lock screen media controls.
  [self setupAudioSessionForPlayback];
  [self setupLifecycleNotificationsIfNeeded];
#endif
  _isPlaying = YES;
  [self updatePlayingState];
#if TARGET_OS_IOS
  // Only update NowPlayingInfo if RemoteCommandCenter has been configured
  if (_isRemoteCommandCenterConfigured) {
    [self updateNowPlayingInfo];
  }
#endif
}

- (void)pauseWithError:(FlutterError *_Nullable *_Nonnull)error {
  _isPlaying = NO;
  [self updatePlayingState];
#if TARGET_OS_IOS
  // Only update NowPlayingInfo if RemoteCommandCenter has been configured
  if (_isRemoteCommandCenterConfigured) {
    [self updateNowPlayingInfo];
  }
#endif
}

- (nullable NSNumber *)position:(FlutterError *_Nullable *_Nonnull)error {
  return @(FVPCMTimeToMillis([_player currentTime]));
}

- (void)seekTo:(NSInteger)position completion:(void (^)(FlutterError *_Nullable))completion {
  CMTime targetCMTime = CMTimeMake(position, 1000);
  CMTimeValue duration = _player.currentItem.asset.duration.value;
  // Without adding tolerance when seeking to duration,
  // seekToTime will never complete, and this call will hang.
  // see issue https://github.com/flutter/flutter/issues/124475.
  CMTime tolerance = position == duration ? CMTimeMake(1, 1000) : kCMTimeZero;
  [_player seekToTime:targetCMTime
        toleranceBefore:tolerance
         toleranceAfter:tolerance
      completionHandler:^(BOOL completed) {
        if (completion) {
          dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil);
          });
        }
      }];
}

- (void)setLooping:(BOOL)looping error:(FlutterError *_Nullable *_Nonnull)error {
  _isLooping = looping;
}

- (void)setVolume:(double)volume error:(FlutterError *_Nullable *_Nonnull)error {
  _player.volume = (float)((volume < 0.0) ? 0.0 : ((volume > 1.0) ? 1.0 : volume));
}

- (void)setPlaybackSpeed:(double)speed error:(FlutterError *_Nullable *_Nonnull)error {
  _targetPlaybackSpeed = @(speed);
  [self updatePlayingState];
}

#pragma mark - Private

- (int64_t)duration {
  // Note: https://openradar.appspot.com/radar?id=4968600712511488
  // `[AVPlayerItem duration]` can be `kCMTimeIndefinite`,
  // use `[[AVPlayerItem asset] duration]` instead.
  return FVPCMTimeToMillis([[[_player currentItem] asset] duration]);
}

#if TARGET_OS_IOS
#pragma mark - Media Controls (RemoteCommandCenter / NowPlayingInfo)

- (void)setupAudioSessionForPlayback {
  NSError *error = nil;
  AVAudioSession *session = [AVAudioSession sharedInstance];

  // Set category to playback for background audio
  // Use AVAudioSessionModeDefault for better background compatibility
  [session setCategory:AVAudioSessionCategoryPlayback
                  mode:AVAudioSessionModeDefault
               options:0
                 error:&error];
  if (error) {
    NSLog(@"[VideoPlayer] Failed to set audio session category: %@", error);
    return;
  }

  // Activate the audio session
  [session setActive:YES error:&error];
  if (error) {
    NSLog(@"[VideoPlayer] Failed to activate audio session: %@", error);
  }
}

- (void)setupRemoteCommandCenterIfNeeded {
  if (_isRemoteCommandCenterConfigured) {
    return;
  }

  [self setupRemoteCommandCenter];
}

- (void)setupLifecycleNotificationsIfNeeded {
  if (_lifecycleNotificationsRegistered) {
    return;
  }

  // Register for willResignActive - fires BEFORE app goes to background
  // This is the key timing to ensure audio continues
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(applicationWillResignActive:)
                                               name:UIApplicationWillResignActiveNotification
                                             object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(applicationDidEnterBackground:)
                                               name:UIApplicationDidEnterBackgroundNotification
                                             object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(applicationWillEnterForeground:)
                                               name:UIApplicationWillEnterForegroundNotification
                                             object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(applicationDidBecomeActive:)
                                               name:UIApplicationDidBecomeActiveNotification
                                             object:nil];

  // Register for audio session interruption (e.g., when another app starts playing)
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(handleAudioSessionInterruption:)
                                               name:AVAudioSessionInterruptionNotification
                                             object:[AVAudioSession sharedInstance]];

  _lifecycleNotificationsRegistered = YES;
  NSLog(@"[VideoPlayer] Lifecycle notifications registered for background playback");
}

- (void)applicationWillResignActive:(NSNotification *)notification {
  // This fires BEFORE the app goes to background
  NSLog(@"[VideoPlayer] App will resign active, isPlaying: %@, rate: %f",
        _isPlaying ? @"YES" : @"NO", _player.rate);

  if (_isPlaying) {
    // Activate audio session before going to background
    NSError *error = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:0
                   error:&error];
    [session setActive:YES error:&error];

    if (!error) {
      NSLog(@"[VideoPlayer] Audio session prepared for background (mode: Default)");
    }
    // Note: FVPNativeVideoView handles detaching player from layer for PlatformView mode
  }
}

- (void)applicationDidEnterBackground:(NSNotification *)notification {
  // Remember if we were playing to continue playback in background
  _wasPlayingBeforeBackground = _isPlaying;
  NSLog(@"[VideoPlayer] App entered background, isPlaying: %@, rate: %f",
        _isPlaying ? @"YES" : @"NO", _player.rate);

  if (_isPlaying) {
    // Double-check rate is maintained after entering background
    float targetRate = _targetPlaybackSpeed ? _targetPlaybackSpeed.floatValue : 1.0f;
    if (_player.rate == 0) {
      // Player was paused by system - restart it
      _player.rate = targetRate;
      NSLog(@"[VideoPlayer] Player rate was 0, restored to %f in background", targetRate);
    } else {
      NSLog(@"[VideoPlayer] Background playback continuing with rate: %f", _player.rate);
    }
  }
}

- (void)applicationWillEnterForeground:(NSNotification *)notification {
  NSLog(@"[VideoPlayer] App will enter foreground");
  // Video tracks are not disabled, so no need to re-enable
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
  NSLog(@"[VideoPlayer] App became active, wasPlayingBeforeBackground: %@, isPlaying: %@, rate: %f",
        _wasPlayingBeforeBackground ? @"YES" : @"NO", _isPlaying ? @"YES" : @"NO", _player.rate);

  // Check if player was stopped by another app (e.g., audio session interruption)
  // If our flag says playing but player rate is 0, sync our state
  if (_isPlaying && _player.rate == 0) {
    NSLog(@"[VideoPlayer] Player was stopped externally, syncing state to paused");
    _isPlaying = NO;
    // A stop in the background is not reported to Dart when it happens (see the rate observer),
    // so Dart still believes it is playing. Report it now so that the app's controls match.
    if (!_disposed) {
      [self.eventListener videoPlayerDidSetPlaying:NO];
    }
  }

  // Only update playing state if we're actually playing
  if (_isPlaying) {
    [self updatePlayingState];
    [self updateNowPlayingInfo];
  }
}

- (void)handleAudioSessionInterruption:(NSNotification *)notification {
  NSDictionary *userInfo = notification.userInfo;
  AVAudioSessionInterruptionType interruptionType =
      [userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];

  if (interruptionType == AVAudioSessionInterruptionTypeBegan) {
    // Another app started playing - our playback was interrupted
    NSLog(@"[VideoPlayer] Audio session interrupted (another app started playing)");
    if (_isPlaying) {
      _isPlaying = NO;
      // Don't call updatePlayingState here - the system already paused us
      // Just update our internal state and UI
      [self updateNowPlayingInfo];
    }
  } else if (interruptionType == AVAudioSessionInterruptionTypeEnded) {
    // Interruption ended - check if we should resume
    AVAudioSessionInterruptionOptions options =
        [userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
    NSLog(@"[VideoPlayer] Audio session interruption ended, shouldResume: %@",
          (options & AVAudioSessionInterruptionOptionShouldResume) ? @"YES" : @"NO");
    // Don't auto-resume - let the user decide
    // If they want to resume, they'll tap play in our app or RemoteCommandCenter
  }
}

- (void)setupRemoteCommandCenter {
  MPRemoteCommandCenter *commandCenter = [MPRemoteCommandCenter sharedCommandCenter];

  // Remove ALL existing handlers (from any player instance) before adding new ones.
  // This ensures clean takeover when switching between tracks.
  // Using removeTarget:nil removes handlers from all targets.
  [commandCenter.playCommand removeTarget:nil];
  [commandCenter.pauseCommand removeTarget:nil];
  [commandCenter.togglePlayPauseCommand removeTarget:nil];
  [commandCenter.changePlaybackPositionCommand removeTarget:nil];
  [commandCenter.nextTrackCommand removeTarget:nil];
  [commandCenter.previousTrackCommand removeTarget:nil];

  // Use target-action pattern instead of blocks for proper removeTarget:self support
  commandCenter.playCommand.enabled = YES;
  [commandCenter.playCommand addTarget:self action:@selector(handlePlayCommand:)];

  commandCenter.pauseCommand.enabled = YES;
  [commandCenter.pauseCommand addTarget:self action:@selector(handlePauseCommand:)];

  commandCenter.togglePlayPauseCommand.enabled = YES;
  [commandCenter.togglePlayPauseCommand addTarget:self
                                           action:@selector(handleTogglePlayPauseCommand:)];

  if (!_isLiveStream) {
    commandCenter.changePlaybackPositionCommand.enabled = YES;
    [commandCenter.changePlaybackPositionCommand
        addTarget:self
           action:@selector(handleChangePlaybackPositionCommand:)];
  } else {
    commandCenter.changePlaybackPositionCommand.enabled = NO;
  }

  commandCenter.nextTrackCommand.enabled = YES;
  [commandCenter.nextTrackCommand addTarget:self action:@selector(handleNextTrackCommand:)];

  commandCenter.previousTrackCommand.enabled = YES;
  [commandCenter.previousTrackCommand addTarget:self action:@selector(handlePreviousTrackCommand:)];

  _isRemoteCommandCenterConfigured = YES;
  NSLog(@"[VideoPlayer] Remote Command Center configured with target-action pattern");
}

#pragma mark - Remote Command Handlers

- (MPRemoteCommandHandlerStatus)handlePlayCommand:(MPRemoteCommandEvent *)event {
  NSLog(@"[VideoPlayer] RemoteCommand: PLAY received, isPlaying=%@", _isPlaying ? @"YES" : @"NO");
  if (!_disposed) {
    _isPlaying = YES;
    [self updatePlayingState];
    [self updateNowPlayingInfo];
  }
  return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handlePauseCommand:(MPRemoteCommandEvent *)event {
  NSLog(@"[VideoPlayer] RemoteCommand: PAUSE received, isPlaying=%@", _isPlaying ? @"YES" : @"NO");
  if (!_disposed) {
    _isPlaying = NO;
    [self updatePlayingState];
    [self updateNowPlayingInfo];
  }
  return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handleTogglePlayPauseCommand:(MPRemoteCommandEvent *)event {
  NSLog(@"[VideoPlayer] RemoteCommand: TOGGLE received, isPlaying=%@", _isPlaying ? @"YES" : @"NO");
  if (!_disposed) {
    _isPlaying = !_isPlaying;
    [self updatePlayingState];
    [self updateNowPlayingInfo];
    NSLog(@"[VideoPlayer] RemoteCommand: TOGGLE completed, isPlaying=%@",
          _isPlaying ? @"YES" : @"NO");
  }
  return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handleChangePlaybackPositionCommand:(MPRemoteCommandEvent *)event {
  if (!_disposed) {
    MPChangePlaybackPositionCommandEvent *positionEvent =
        (MPChangePlaybackPositionCommandEvent *)event;
    CMTime targetTime = CMTimeMakeWithSeconds(positionEvent.positionTime, NSEC_PER_SEC);
    NSLog(@"[VideoPlayer] RemoteCommand: SEEK to %.2f seconds", positionEvent.positionTime);

    // Update NowPlayingInfo with target position immediately for responsive UI
    [self updateNowPlayingInfoWithElapsedTime:positionEvent.positionTime];

    // Seek to the target time with completion handler
    __weak typeof(self) weakSelf = self;
    [_player seekToTime:targetTime
          toleranceBefore:kCMTimeZero
           toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
          __strong typeof(weakSelf) strongSelf = weakSelf;
          if (strongSelf && !strongSelf->_disposed && finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
              // Update again with actual position after seek completes
              [strongSelf updateNowPlayingInfo];
            });
          }
        }];
  }
  return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handleNextTrackCommand:(MPRemoteCommandEvent *)event {
  NSLog(@"[VideoPlayer] RemoteCommand: NEXT received");
  if (!_disposed && self.eventListener) {
    [self.eventListener videoPlayerDidRequestNextTrack];
  }
  return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)handlePreviousTrackCommand:(MPRemoteCommandEvent *)event {
  NSLog(@"[VideoPlayer] RemoteCommand: PREVIOUS received");
  if (!_disposed && self.eventListener) {
    [self.eventListener videoPlayerDidRequestPreviousTrack];
  }
  return MPRemoteCommandHandlerStatusSuccess;
}

- (void)cleanupRemoteCommandCenter {
  MPRemoteCommandCenter *commandCenter = [MPRemoteCommandCenter sharedCommandCenter];

  // Remove ALL command targets (from any player instance)
  [commandCenter.playCommand removeTarget:nil];
  [commandCenter.pauseCommand removeTarget:nil];
  [commandCenter.togglePlayPauseCommand removeTarget:nil];
  [commandCenter.changePlaybackPositionCommand removeTarget:nil];
  [commandCenter.nextTrackCommand removeTarget:nil];
  [commandCenter.previousTrackCommand removeTarget:nil];

  // Disable commands
  commandCenter.playCommand.enabled = NO;
  commandCenter.pauseCommand.enabled = NO;
  commandCenter.togglePlayPauseCommand.enabled = NO;
  commandCenter.changePlaybackPositionCommand.enabled = NO;
  commandCenter.nextTrackCommand.enabled = NO;
  commandCenter.previousTrackCommand.enabled = NO;

  // Clear Now Playing Info
  [[MPNowPlayingInfoCenter defaultCenter] setNowPlayingInfo:nil];

  // Deactivate the audio session so this app does not keep holding it after the
  // player is cleaned up.
  //
  // Intentionally does NOT pass AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation.
  // With that option, a music app that this player interrupted resumes on its own
  // whenever a player is cleaned up: when the user closes the player, and also
  // briefly when switching from one video to the next (cleanup of the old player
  // runs before the new one starts). Watching a video is not "temporary audio",
  // so other apps are left paused and the user resumes them when they want to.
  NSError *error = nil;
  [[AVAudioSession sharedInstance] setActive:NO error:&error];
  if (error) {
    NSLog(@"[VideoPlayer] Failed to deactivate audio session: %@", error);
  }

  _isRemoteCommandCenterConfigured = NO;
  _currentMetadata = nil;
  NSLog(@"[VideoPlayer] Remote Command Center cleaned up");
}

- (void)updateNowPlayingInfo {
  Float64 currentTime = CMTimeGetSeconds([_player currentTime]);
  [self updateNowPlayingInfoWithElapsedTime:currentTime];
}

- (void)updateNowPlayingInfoWithElapsedTime:(Float64)elapsedTime {
  NSMutableDictionary *nowPlayingInfo = [NSMutableDictionary dictionary];

  // Duration
  Float64 duration = CMTimeGetSeconds([[[_player currentItem] asset] duration]);
  if (!isnan(duration) && duration > 0 && !_isLiveStream) {
    nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = @(duration);
  }

  // Current time - use provided elapsed time
  if (!isnan(elapsedTime) && !_isLiveStream) {
    nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(elapsedTime);
  }

  // Playback rate
  nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = @(_isPlaying ? _player.rate : 0.0);

  // Live stream flag
  if (_isLiveStream) {
    nowPlayingInfo[MPNowPlayingInfoPropertyIsLiveStream] = @YES;
  }

  // Apply custom metadata if set
  if (_currentMetadata) {
    [nowPlayingInfo addEntriesFromDictionary:_currentMetadata];
  } else {
    // Default title
    nowPlayingInfo[MPMediaItemPropertyTitle] = @"--";
  }

  [[MPNowPlayingInfoCenter defaultCenter] setNowPlayingInfo:nowPlayingInfo];
}

- (void)setNowPlayingMetadataWithTitle:(nullable NSString *)title
                                artist:(nullable NSString *)artist
                                 album:(nullable NSString *)album
                            artworkUrl:(nullable NSString *)artworkUrl
                          isLiveStream:(BOOL)isLiveStream {
  // Set up RemoteCommandCenter when metadata is first set
  // This ensures splash videos don't show in lock screen media controls
  [self setupRemoteCommandCenterIfNeeded];

  _isLiveStream = isLiveStream;

  NSMutableDictionary *metadata = [NSMutableDictionary dictionary];

  if (title) {
    metadata[MPMediaItemPropertyTitle] = title;
  }
  if (artist) {
    metadata[MPMediaItemPropertyArtist] = artist;
  }
  if (album) {
    metadata[MPMediaItemPropertyAlbumTitle] = album;
  }

  // Load artwork asynchronously
  if (artworkUrl && artworkUrl.length > 0) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      NSURL *url = [NSURL URLWithString:artworkUrl];
      NSData *data = [NSData dataWithContentsOfURL:url];
      if (data) {
        UIImage *image = [UIImage imageWithData:data];
        if (image) {
          MPMediaItemArtwork *artwork =
              [[MPMediaItemArtwork alloc] initWithBoundsSize:image.size
                                              requestHandler:^UIImage *_Nonnull(CGSize size) {
                                                return image;
                                              }];
          dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableDictionary *updatedMetadata =
                [self->_currentMetadata mutableCopy] ?: [NSMutableDictionary dictionary];
            updatedMetadata[MPMediaItemPropertyArtwork] = artwork;
            self->_currentMetadata = [updatedMetadata copy];
            [self updateNowPlayingInfo];
          });
        }
      }
    });
  }

  _currentMetadata = [metadata copy];
  [self updateNowPlayingInfo];
}

- (void)clearNowPlayingMetadata {
  [self cleanupRemoteCommandCenter];
}

#endif

#pragma mark - Data source replacement (Pigeon API)

- (void)replaceDataSourceWithOptions:(FVPCreationOptions *)options
                               error:(FlutterError *_Nullable *_Nonnull)error {
  if (_disposed) {
    *error = [FlutterError errorWithCode:@"video_player"
                                 message:@"The player has been disposed."
                                 details:nil];
    return;
  }
  @try {
    AVPlayerItem *item = [FVPVideoPlayer playerItemWithCreationOptions:options];
    [self replacePlayerItem:item];
  } @catch (NSException *exception) {
    *error = [FlutterError errorWithCode:@"video_player" message:exception.reason details:nil];
  }
}

#pragma mark - Picture in Picture

#if TARGET_OS_IOS

- (BOOL)supportsPictureInPicture {
  return [AVPictureInPictureController isPictureInPictureSupported];
}

- (BOOL)keepsPlayerLayerAttachedInBackground {
  return _isPictureInPictureActive || _isPictureInPictureStarting ||
         (_pictureInPictureAutoEnterEnabled && _pictureInPictureController != nil);
}

- (void)setPictureInPictureLayer:(AVPlayerLayer *)pictureInPictureLayer {
  _pictureInPictureLayer = pictureInPictureLayer;
  [self ensurePictureInPictureController];
}

/// Whether this player should currently own a Picture in Picture controller.
///
/// The system starts Picture in Picture on its own when the app moves to the background while a
/// player layer that it considers full screen (for example one spanning the width of the screen)
/// is playing, regardless of `canStartPictureInPictureAutomaticallyFromInline`. The only way to
/// prevent that is to not have a controller at all. So the controller only exists while Picture in
/// Picture is enabled (see `setPictureInPictureAutoEnterEnabled:error:`) or while a session is
/// active or starting.
- (BOOL)wantsPictureInPictureController {
  return _pictureInPictureAutoEnterEnabled || _isPictureInPictureActive ||
         _isPictureInPictureStarting;
}

/// Returns the Picture in Picture controller for the current layer, creating it if needed.
///
/// Returns nil when Picture in Picture is unsupported for this player, when it is disabled, or
/// when no layer has been attached yet. While a Picture in Picture session is active or starting,
/// the existing controller is kept even if a different layer has since been attached; it is
/// rebound once the session ends. When Picture in Picture is disabled and no session is active,
/// an existing controller is released.
- (nullable AVPictureInPictureController *)ensurePictureInPictureController {
  if (_disposed || ![self supportsPictureInPicture]) {
    return nil;
  }
  if (![self wantsPictureInPictureController]) {
    if (_pictureInPictureController) {
      _pictureInPictureController.delegate = nil;
      _pictureInPictureController = nil;
      NSLog(@"[VideoPlayer] Picture in Picture controller released (disabled)");
    }
    return nil;
  }
  AVPlayerLayer *layer = _pictureInPictureLayer;
  if (!layer) {
    return _pictureInPictureController;
  }
  if (_pictureInPictureController) {
    if (_pictureInPictureController.playerLayer == layer || _isPictureInPictureActive ||
        _isPictureInPictureStarting) {
      return _pictureInPictureController;
    }
    _pictureInPictureController.delegate = nil;
  }
  _pictureInPictureController = [[AVPictureInPictureController alloc] initWithPlayerLayer:layer];
  _pictureInPictureController.delegate = self;
  [self applyPictureInPictureParams];
  NSLog(@"[VideoPlayer] Picture in Picture controller %@",
        _pictureInPictureController ? @"created" : @"could not be created");
  return _pictureInPictureController;
}

- (void)applyPictureInPictureParams {
  if (@available(iOS 14.2, *)) {
    _pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline =
        _pictureInPictureAutoEnterEnabled;
  }
}

- (nullable NSNumber *)isPictureInPictureSupported:(FlutterError *_Nullable *_Nonnull)error {
  return @([self supportsPictureInPicture]);
}

// Also enables or disables Picture in Picture for this player as a whole: while disabled, no
// controller is kept, so neither the system nor `startPictureInPicture:` can start a session.
- (void)setPictureInPictureAutoEnterEnabled:(BOOL)autoEnterEnabled
                                      error:(FlutterError *_Nullable *_Nonnull)error {
  _pictureInPictureAutoEnterEnabled = autoEnterEnabled;
  [self ensurePictureInPictureController];
  [self applyPictureInPictureParams];
  NSLog(@"[VideoPlayer] Picture in Picture auto-enter %@",
        autoEnterEnabled ? @"enabled" : @"disabled");
}

- (nullable NSNumber *)startPictureInPicture:(FlutterError *_Nullable *_Nonnull)error {
  AVPictureInPictureController *controller = [self ensurePictureInPictureController];
  if (!controller) {
    NSLog(@"[VideoPlayer] Picture in Picture unavailable (unsupported, disabled, or no player "
          @"layer attached)");
    return @NO;
  }
  if (controller.isPictureInPictureActive) {
    return @YES;
  }
  if (!controller.isPictureInPicturePossible) {
    NSLog(@"[VideoPlayer] Picture in Picture is not possible right now");
    return @NO;
  }
  _isPictureInPictureStarting = YES;
  [controller startPictureInPicture];
  NSLog(@"[VideoPlayer] Picture in Picture start requested");
  return @YES;
}

- (void)stopPictureInPicture:(FlutterError *_Nullable *_Nonnull)error {
  if (_pictureInPictureController.isPictureInPictureActive || _isPictureInPictureStarting) {
    // The app ends the session to keep watching in the app, the same as when the user taps the
    // "return to app" button: do not let the pause the system applies while the session stops
    // become the playing state (see the rate observer).
    if (_pictureInPictureController.isPictureInPictureActive) {
      _isRestoringFromPictureInPicture = YES;
      _didResumeDuringPictureInPictureRestore = NO;
    }
    [_pictureInPictureController stopPictureInPicture];
    NSLog(@"[VideoPlayer] Picture in Picture stop requested");
  }
}

#pragma mark AVPictureInPictureControllerDelegate

- (void)pictureInPictureControllerWillStartPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
  _isPictureInPictureStarting = YES;
  NSLog(@"[VideoPlayer] Picture in Picture will start");
}

- (void)pictureInPictureControllerDidStartPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
  _isPictureInPictureStarting = NO;
  _isPictureInPictureActive = YES;
  _isRestoringFromPictureInPicture = NO;
  _didResumeDuringPictureInPictureRestore = NO;
  NSLog(@"[VideoPlayer] Picture in Picture did start");
  if (!_disposed &&
      [self.eventListener respondsToSelector:@selector(videoPlayerDidStartPictureInPicture)]) {
    [self.eventListener videoPlayerDidStartPictureInPicture];
  }
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController
    failedToStartPictureInPictureWithError:(NSError *)error {
  _isPictureInPictureStarting = NO;
  _isPictureInPictureActive = NO;
  NSLog(@"[VideoPlayer] Picture in Picture failed to start: %@", error);
  if (!_disposed &&
      [self.eventListener respondsToSelector:@selector(videoPlayerDidStopPictureInPicture)]) {
    [self.eventListener videoPlayerDidStopPictureInPicture];
  }
}

- (void)pictureInPictureControllerWillStopPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
  NSLog(@"[VideoPlayer] Picture in Picture will stop");
}

- (void)pictureInPictureControllerDidStopPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
  _isPictureInPictureStarting = NO;
  _isPictureInPictureActive = NO;
  NSLog(@"[VideoPlayer] Picture in Picture did stop");
  if (_isRestoringFromPictureInPicture) {
    // The system may have paused the player while the session was stopping.
    [self resumeAfterPictureInPictureRestoreIfNeeded];
    _isRestoringFromPictureInPicture = NO;
    _didResumeDuringPictureInPictureRestore = NO;
  }
  if (!_disposed &&
      [self.eventListener respondsToSelector:@selector(videoPlayerDidStopPictureInPicture)]) {
    [self.eventListener videoPlayerDidStopPictureInPicture];
  }
  // Rebind to the current layer in case the platform view was recreated during the session.
  [self ensurePictureInPictureController];
}

/// Re-applies the playing state if the system paused the player while returning to the app from
/// the Picture in Picture window.
- (void)resumeAfterPictureInPictureRestoreIfNeeded {
  if (_disposed || !_isRestoringFromPictureInPicture || !_isInitialized || !_isPlaying) {
    return;
  }
  if (_player.rate == 0) {
    NSLog(@"[VideoPlayer] Picture in Picture: resuming playback after returning to the app");
    [self updatePlayingState];
  }
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:
        (void (^)(BOOL restored))completionHandler {
  NSLog(@"[VideoPlayer] Picture in Picture requested user interface restore");
  _isRestoringFromPictureInPicture = YES;
  _didResumeDuringPictureInPictureRestore = NO;
  if (!_disposed &&
      [self.eventListener respondsToSelector:@selector
                          (videoPlayerDidRequestPictureInPictureUserInterfaceRestore)]) {
    [self.eventListener videoPlayerDidRequestPictureInPictureUserInterfaceRestore];
  }
  // Restoring the UI is the app's responsibility (handled on the Dart side); complete right away.
  completionHandler(YES);
}

#else

- (nullable NSNumber *)isPictureInPictureSupported:(FlutterError *_Nullable *_Nonnull)error {
  return @NO;
}

- (void)setPictureInPictureAutoEnterEnabled:(BOOL)autoEnterEnabled
                                      error:(FlutterError *_Nullable *_Nonnull)error {
  // macOS: Picture in Picture is not supported.
}

- (nullable NSNumber *)startPictureInPicture:(FlutterError *_Nullable *_Nonnull)error {
  return @NO;
}

- (void)stopPictureInPicture:(FlutterError *_Nullable *_Nonnull)error {
}

#endif

#pragma mark - Pigeon API for Now Playing Metadata

- (void)setNowPlayingMetadata:(FVPNowPlayingMetadata *)metadata
                        error:(FlutterError *_Nullable *_Nonnull)error {
#if TARGET_OS_IOS
  [self setNowPlayingMetadataWithTitle:metadata.title
                                artist:metadata.artist
                                 album:metadata.album
                            artworkUrl:metadata.artworkUrl
                          isLiveStream:metadata.isLiveStream];
#else
  // macOS: Media controls not supported
  (void)metadata;
#endif
}

- (void)clearNowPlayingMetadataWithError:(FlutterError *_Nullable *_Nonnull)error {
#if TARGET_OS_IOS
  [self clearNowPlayingMetadata];
#endif
}

@end
