/** A signed-in device (app/Models/Device.php toSummary). */
export type Device = {
    id: number;
    name: string;
    platform: string;
    team: string;
    lastUsedAt: number | null;
    dictations: number;
    audioSeconds: number;
    signedOut: boolean;
};

export const platformLabels: Record<string, string> = { mac: "Mac", ios: "iPhone", other: "Other" };
