// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

package io.flutter.plugins.videoplayer;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertThrows;
import static org.junit.Assert.assertTrue;
import static org.robolectric.Shadows.shadowOf;

import android.app.ForegroundServiceStartNotAllowedException;
import android.app.Service;
import android.content.Intent;
import androidx.media3.common.ForwardingPlayer;
import androidx.media3.common.MediaItem;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.test.core.app.ApplicationProvider;
import org.junit.After;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.android.controller.ServiceController;
import org.robolectric.annotation.Config;

@RunWith(RobolectricTestRunner.class)
@Config(sdk = 34)
public class VideoPlayerMediaServiceTest {
  private final ServiceController<VideoPlayerMediaService> controller =
      Robolectric.buildService(VideoPlayerMediaService.class);
  private final VideoPlayerMediaService service = controller.get();
  private final ExoPlayer player =
      new ExoPlayer.Builder(ApplicationProvider.getApplicationContext()).build();

  @After
  public void tearDown() {
    controller.destroy();
    VideoPlayerMediaService.clearPlayer();
    player.release();
  }

  @Test
  public void creationWithoutStartDoesNotPromote() {
    controller.create();
    assertNull(shadowOf(service).getLastForegroundNotification());
    assertFalse(shadowOf(service).isStoppedBySelf());
  }

  @Test
  public void nullRestartStopsWithoutPromotionEvenWithPlayer() {
    setUpMedia();
    assertStopsWithoutPromotion(null);
  }

  @Test
  public void missingPlayerStopsWithoutPromotion() {
    controller.create();
    assertStopsWithoutPromotion(new Intent());
  }

  @Test
  public void emptyPlayerStopsWithoutPromotion() {
    VideoPlayerMediaService.setPlayer(player);
    controller.create();
    assertStopsWithoutPromotion(new Intent());
  }

  private void assertStopsWithoutPromotion(Intent intent) {
    assertEquals(Service.START_NOT_STICKY, service.onStartCommand(intent, 0, 7));
    assertEquals(7, shadowOf(service).getStopSelfId());
    assertNull(shadowOf(service).getLastForegroundNotification());
  }

  private void setUpMedia() {
    player.setMediaItem(MediaItem.fromUri("file:///video.mp4"));
    VideoPlayerMediaService.setPlayer(player);
    controller.create();
  }

  @Test
  public void promotesOnEveryStartEvenBeforePlayback() {
    setUpMedia();
    assertEquals(Service.START_STICKY, service.onStartCommand(new Intent(), 0, 1));
    assertNotNull(shadowOf(service).getLastForegroundNotification());
    service.stopForeground(Service.STOP_FOREGROUND_REMOVE);
    assertEquals(Service.START_STICKY, service.onStartCommand(new Intent(), 0, 2));
    assertTrue(shadowOf(service).isLastForegroundNotificationAttached());
  }

  @Test
  public void deniedStartWhilePausedStopsService() {
    setUpMedia();
    shadowOf(service)
        .setThrowInStartForeground(new ForegroundServiceStartNotAllowedException("denied"));
    assertEquals(Service.START_NOT_STICKY, service.onStartCommand(new Intent(), 0, 3));
    assertEquals(3, shadowOf(service).getStopSelfId());
  }

  @Test
  public void deniedStartDuringPlaybackKeepsSession() {
    player.setMediaItem(MediaItem.fromUri("file:///video.mp4"));
    VideoPlayerMediaService.setPlayer(
        new ForwardingPlayer(player) {
          @Override
          public boolean isPlaying() {
            return true;
          }
        });
    controller.create();
    shadowOf(service)
        .setThrowInStartForeground(new ForegroundServiceStartNotAllowedException("denied"));
    assertEquals(Service.START_STICKY, service.onStartCommand(new Intent(), 0, 4));
    assertFalse(shadowOf(service).isStoppedBySelf());
  }

  @Test
  public void unrelatedIllegalStateIsNotSwallowed() {
    setUpMedia();
    shadowOf(service).setThrowInStartForeground(new IllegalStateException("unrelated"));
    assertThrows(IllegalStateException.class, () -> service.onStartCommand(new Intent(), 0, 5));
  }
}
