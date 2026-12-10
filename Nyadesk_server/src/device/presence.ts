import { FIVE_MINUTES_MS, type Env } from "../types";

const PEERS_KEY = "peers";
const MAX_ACTIVE_PEERS = 32;

export class DevicePresence {
  constructor(
    private readonly kv: DurableObjectStorage["kv"],
    private readonly devices: Env["DEVICE_DO"],
  ) {}

  track(deviceId: string): void {
    const peers = this.activePeers().filter(([peer]) => peer !== deviceId);
    peers.sort((a, b) => b[1] - a[1]);
    peers.unshift([deviceId, Date.now() + FIVE_MINUTES_MS]);
    this.kv.put(PEERS_KEY, Object.fromEntries(peers.slice(0, MAX_ACTIVE_PEERS)));
  }

  async broadcast(deviceId: string, online: boolean, peers = this.activePeers().map(([peer]) => peer)): Promise<void> {
    await Promise.allSettled(peers.map(async (peer) => {
      await this.devices.getByName(peer).receivePresence(deviceId, online);
    }));
  }

  private activePeers(): [string, number][] {
    const peers = this.kv.get<Record<string, number>>(PEERS_KEY) ?? {};
    const now = Date.now();
    return Object.entries(peers).filter(([, expiresAt]) => expiresAt > now);
  }
}
