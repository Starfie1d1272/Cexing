import { getNode, HvigorNode } from '@ohos/hvigor';
import { hapTasks, OhosHapContext, OhosPluginId } from '@ohos/hvigor-ohos-plugin';

const TASK_KEEPING_PERMISSION = 'ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM';

getNode(__filename).afterNodeEvaluate((node: HvigorNode) => {
  const variant = process.env.VARIANT ?? 'default';
  if (variant !== 'default' && variant !== 'no-acl') {
    throw new Error('Unknown Cexing HAP variant: ' + variant);
  }
  const acl = variant === 'default';
  const context = node.getContext(OhosPluginId.OHOS_HAP_PLUGIN) as OhosHapContext;
  const profile = context.getBuildProfileOpt();
  const options = profile.buildOption ?? {};
  const ark = options.arkOptions ?? {};
  ark.buildProfileFields = { ...ark.buildProfileFields, TASK_KEEPING_ACL: acl };
  options.arkOptions = ark;
  profile.buildOption = options;
  context.setBuildProfileOpt(profile);

  if (!acl) {
    const manifest = context.getModuleJsonOpt();
    manifest.module.requestPermissions = (manifest.module.requestPermissions ?? []).filter(
      (permission) => permission.name !== TASK_KEEPING_PERMISSION
    );
    for (const ability of manifest.module.abilities ?? []) {
      if (ability.name === 'EntryAbility') {
        ability.backgroundModes = (ability.backgroundModes ?? []).filter((mode) => mode !== 'taskKeeping');
      }
    }
    context.setModuleJsonOpt(manifest);
  }
});

export default {
  system: hapTasks,
  plugins: []
}
