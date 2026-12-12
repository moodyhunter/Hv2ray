import backupModelTest from './BackupModel.test';
import backupStoreTest from './BackupStore.test';
import configManagerTest from './ConfigManager.test';
import configModelTest from './ConfigModel.test';
import geoAssetsTest from './GeoAssets.test';
import geoStoreTest from './GeoStore.test';
import launchPlanTest from './LaunchPlan.test';
import runtimeSupportTest from './RuntimeSupport.test';
import shareLinkDecodeTest from './ShareLinkDecode.test';
import shareLinkTest from './ShareLink.test';
import subscriptionModelTest from './SubscriptionModel.test';

export default function testsuite() {
  backupModelTest();
  backupStoreTest();
  configModelTest();
  configManagerTest();
  geoAssetsTest();
  geoStoreTest();
  launchPlanTest();
  runtimeSupportTest();
  shareLinkDecodeTest();
  shareLinkTest();
  subscriptionModelTest();
}
