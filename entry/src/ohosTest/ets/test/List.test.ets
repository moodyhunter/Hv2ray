import backupModelTest from './BackupModel.test';
import backupStoreTest from './BackupStore.test';
import configModelTest from './ConfigModel.test';
import launchPlanTest from './LaunchPlan.test';
import runtimeSupportTest from './RuntimeSupport.test';
import shareLinkDecodeTest from './ShareLinkDecode.test';
import shareLinkTest from './ShareLink.test';

export default function testsuite() {
  backupModelTest();
  backupStoreTest();
  configModelTest();
  launchPlanTest();
  runtimeSupportTest();
  shareLinkDecodeTest();
  shareLinkTest();
}
