#!/usr/bin/env python3
"""Source-contract tests for [T-115-volume-slider]: read-replies TTS volume.

Covers the working-tree capsule volume slider (cloud + System paths), the
shared UserDefaults key with the settings-page slider, and the
SpeechControlling.applySpeechVolume hook. Static checks only; no device /
config changes.
"""
import unittest

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLAYER = (ROOT / 'src/ios/Providers/Voice/VoiceOutputPlayer.swift').read_text()
RESOLVER = (ROOT / 'src/ios/Providers/Voice/VoiceProviderResolver.swift').read_text()
CONTROL = (ROOT / 'src/ios/Views/Chat/Voice/SpeechPlayerControl.swift').read_text()
VM = (ROOT / 'src/ios/Agent/Chat/AIChatViewModel.swift').read_text()
SYS = (ROOT / 'src/ios/Providers/Voice/SystemVoiceCatalog.swift').read_text()
KEEPALIVE = (ROOT / 'src/ios/Agent/Background/BackgroundKeepAliveManager.swift').read_text()


class VolumeSliderSource(unittest.TestCase):
    """[T-115-volume-slider] Source-wiring contracts."""

    def test_unified_preference_clamped_and_persisted(self):
        self.assertIn('voice.output.volume', PLAYER)
        self.assertIn('min(maxValue, max(0, v))', PLAYER)
        self.assertIn('guard v.isFinite', PLAYER)
        self.assertIn('static let maxValue: Float = 2.0', PLAYER)
        self.assertIn('defaults.object(forKey: legacyKey)', PLAYER)

    def test_cloud_player_applies_volume_real_time(self):
        # Current unit: setVolume applies immediately; new units pick it up in
        # pumpPlayback alongside rate.
        self.assertIn('func setVolume(_ volume: Float)', PLAYER)
        self.assertIn('player?.volume = ReadAloudVolume.playerVolume(volume)', PLAYER)
        self.assertIn('p.volume = ReadAloudVolume.playerVolume(volume)', PLAYER)
        self.assertIn('p.enableRate = true', PLAYER)  # rate wiring stays intact

    def test_protocol_and_vm_hook(self):
        self.assertIn('func applySpeechVolume(_ volume: Float)', RESOLVER)
        self.assertIn('func applySpeechVolume(_ volume: Float) {', VM)
        self.assertIn('VoiceOutputPreferences.volume = clamped', VM)
        self.assertIn('VoiceOutputPlayer.shared.setVolume(clamped)', VM)
        self.assertIn('ReadAloudVolume.clamp(volume)', VM)

    def test_capsule_slider_writes_both_paths(self):
        self.assertIn('@State private var volume: Float = VoiceOutputPreferences.volume', CONTROL)
        self.assertIn('Slider(value: $volume, in: 0...ReadAloudVolume.maxValue, step: 0.05)', CONTROL)
        self.assertIn('VoiceOutputPreferences.volume = newValue', CONTROL)
        self.assertIn('ReadAloudVolume.write(newValue, to: .standard)', SYS)
        self.assertIn('VoiceOutputPlayer.shared.setVolume(newValue)', CONTROL)
        self.assertIn('applySpeechVolume(newValue)', CONTROL)

    def test_settings_page_and_capsule_share_one_key(self):
        # SystemVoicePreferences.volume reads/writes the SAME "speechVolume"
        # key as BackgroundKeepAliveManager.speechVolume (whose slider lives in
        # EnhancedBackgroundSettingsView) — one slider on either surface moves
        # the other, and the System TTS path reads it at utterance creation.
        self.assertIn('ReadAloudVolume.read(.standard)', SYS)
        self.assertIn('ReadAloudVolume.write(speechVolume, to: .standard)', KEEPALIVE)
        self.assertIn('utterance.volume = ReadAloudVolume.playerVolume(SystemVoicePreferences.volume)',
                      (ROOT / 'src/ios/Providers/Voice/VoiceProvider+System.swift').read_text())

    def test_settings_and_config(self):
        settings = (ROOT / 'src/ios/Views/Settings/EnhancedBackgroundSettingsView.swift').read_text()
        self.assertIn('0.0...ReadAloudVolume.maxValue', settings)
        self.assertIn('ReadAloudVolume.playerVolume(keepAlive.speechVolume)', settings)
        self.assertIn('UserDefaults.didChangeNotification', settings)
        config = (ROOT / 'src/ios/Shared/Config/ConfigRegistry+Builtins.swift').read_text()
        self.assertIn('min: 0.0, max: 2.0', config.split('path: "speech.volume"')[1].split('))')[0])

    def test_cancel_fallback_and_owner(self):
        for m in ('Task.detached', 'front.boostedAudio ?? audio', 'self.queue.first === front',
                  'guard !isPaused else', '!worker.isCancelled', 'input.length <= 8_000_000',
                  'ReadAloudBoost.amplified(audio, gain: gain)', 'front.preparedGain != gain',
                  'removeItem(at: target)', 'removeItem(at: source)'):
            self.assertIn(m, PLAYER)
        self.assertEqual(PLAYER.count('u.boosting?.cancel()'), 2)

    def test_limiter_reference_only(self):
        import math
        self.assertIn('knee + headroom * tanh((magnitude - knee) / headroom)', PLAYER)
        self.assertIn('static let knee: Float = 0.8', PLAYER)
        def shape(x): return x if abs(x)<=0.8 else math.copysign(.8+.2*math.tanh((abs(x)-.8)/.2),x)
        samples = [shape(i/500) for i in range(-1000,1001)]
        self.assertEqual(sorted(samples), samples)
        self.assertTrue(all(abs(x)<=1 for x in samples))
        self.assertEqual(samples, [-x for x in samples[::-1]])
        self.assertEqual(shape(.8), .8)
        self.assertGreater(shape(1.4), .8)

    def test_system_path_semantics_honest(self):
        # System TTS snapshots volume at utterance creation; the code must not
        # pretend mid-utterance real-time changes (the cloud path IS real-time,
        # via VoiceOutputPlayer.setVolume).
        self.assertIn('cannot change volume mid-utterance', RESOLVER)


if __name__ == '__main__':
    unittest.main(verbosity=2)