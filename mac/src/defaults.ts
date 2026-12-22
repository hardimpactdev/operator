/** Macs sold with 16 GB report 16 GiB; anything from 15 GiB counts. Below that, Qwen3.5 4B (about
 * 4 GB) does not load: it would slow the Mac down (App.tsx, the system_info effect). */
export const largeMemoryBytes = 15 * 2 ** 30;

/** True on a Mac where Qwen3.5 4B would be slow beside other apps. */
export function smallMemory(memoryBytes?: number) {
  return memoryBytes !== undefined && memoryBytes < largeMemoryBytes;
}
