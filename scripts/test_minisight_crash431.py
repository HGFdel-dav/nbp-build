import os,re,subprocess,unittest
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]; IOS=ROOT/'src/ios'
RUNTIME=(IOS/'MiniSightInAppRuntime.swift').read_text(); SETTINGS=(IOS/'MiniSightSettings.swift').read_text(); QUOTA=(IOS/'Providers/ProviderQuotaService.swift').read_text(); MULTI=(IOS/'Providers/ProviderMultiKeys.swift').read_text()

def member(src,sig):
 start=src.index(sig);end=src.index('\n    }',start)+6;return src[start:end]

class Crash431(unittest.TestCase):
 def test_only_observe_typed_pet_settings(self):
  self.assertNotIn('UserDefaults.didChangeNotification',RUNTIME)
  for k in ('shownRevision','lyricsEnabled','musicMotion'):
   self.assertIn(f'@AppStorage(MiniSightSettingKey.{k})',RUNTIME)
  self.assertIn('.onChange(of: settingsRevision)',RUNTIME)
  self.assertIn('.onChange(of: lyricsPreference)',RUNTIME)
  self.assertIn('.onChange(of: motionPreference)',RUNTIME)
  self.assertIn('music.setVisible(visible)',RUNTIME)
  self.assertIn('static let shownRevision = "minisight.settings.revision"',SETTINGS)
  self.assertIn('static let lyricsEnabled = "minisight.music.lyrics"',SETTINGS)
  self.assertIn('static let musicMotion = "minisight.music.motion"',SETTINGS)
 def test_resource_change_is_delivered_on_main(self):
  anchor='.onReceive(NotificationCenter.default.publisher(for: MiniSightAssetCatalog.didChange)'
  i=RUNTIME.index(anchor);block=RUNTIME[i:RUNTIME.index('.onReceive(Timer.publish',i)]
  self.assertIn('.receive(on: DispatchQueue.main)',block)
  self.assertIn('refreshPetResources(force: true)',block)
 def test_quota_store_checks_and_writes_main(self):
  block=member(QUOTA,'@MainActor private static func storeScale(')
  self.assertIn('value.isFinite',block)
  self.assertIn('guard defaults.double(forKey: key) != value else { return }',block)
  self.assertIn('defaults.set(value, forKey: key)',block)
  self.assertIn('await Self.storeScale(fresh.quotaPerUnit, root: root)',QUOTA)
  site=member(QUOTA,'    private static func siteScale(')
  self.assertIn('return Self.storedScale(root: root)',site)
  self.assertIn('let pending = scaleTasks[root]',site)
  self.assertLess(site.index('metadataLock.unlock()\n        let result = await task.value'),site.index('let result = await task.value'))
  self.assertNotIn('metadataLock.',block)
 def test_pet_preferences_published_by_real_store(self):
  store=(IOS/'MiniSightConfigStore.swift').read_text()
  for name in ('lyricsEnabled','musicMotion'):
   self.assertIn('didSet { publish(MiniSightSettingKey.'+name+') }',store)
  self.assertIn('d.set(revision, forKey: MiniSightSettingKey.shownRevision)',store)
  self.assertIn('if !shown { MiniSightChatPanel.existing()?.hideForHostDeactivation() }',RUNTIME)
  self.assertIn('if active { activity.refresh() } else { recorder.stopIfNeeded() }',RUNTIME)

if __name__=='__main__':unittest.main(verbosity=2)
