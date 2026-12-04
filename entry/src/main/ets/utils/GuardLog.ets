import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0000;
const TAG: string = 'TVBOX_GUARD';

/** Guard 引擎诊断日志：hilog -x | grep TVBOX_GUARD */
export function guardLog(msg: string): void {
  hilog.info(DOMAIN, TAG, '%{public}s', msg);
}

/** Guard 引擎错误日志 */
export function guardWarn(msg: string): void {
  hilog.warn(DOMAIN, TAG, '%{public}s', msg);
}
