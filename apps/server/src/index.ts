import { fetchRequest } from "./http/router";
import type { Env } from "./types";

export { DeviceDO } from "./device_do";
export { PairingDO } from "./pairing_do";
export { RelayDO } from "./relay_do";

export default { fetch: fetchRequest } satisfies ExportedHandler<Env>;
