import backupModelTest from './BackupModel.test';
import backupStoreTest from './BackupStore.test';
import launchPlanTest from './LaunchPlan.test';
import shareLinkDecodeTest from './ShareLinkDecode.test';
import shareLinkTest from './ShareLink.test';

export default function testsuite() {
  backupModelTest();
  backupStoreTest();
  launchPlanTest();
  shareLinkDecodeTest();
  shareLinkTest();
}