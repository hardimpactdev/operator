import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
    type AccessTarget,
    type AccountAccess,
    createAccountAccess,
    type Device,
    endAccess,
    LOADING_ACCESS,
    type Session,
    timeAgo,
} from "./account-access";
import { type ConfirmedRoute, createConfirmationGate, sendConfirmed } from "./confirm-action";

const session = (id: string, current = false): Session => ({
    id,
    name: "Firefox on Linux",
    ip: "203.0.113.7",
    device: `device-${id}`,
    remembered: false,
    signedInAt: "2026-01-01T09:00:00+00:00",
    lastActiveAt: "2026-01-01T10:00:00+00:00",
    expiresAt: "2026-02-01T09:00:00+00:00",
    current,
    impersonated: false,
    impersonator: null,
});

const device = (id: string, current = false): Device => ({
    id,
    name: "Firefox on Linux",
    description: "Firefox on Linux near Leeds",
    ip: "203.0.113.7",
    lastActiveAt: "2026-01-01T10:00:00+00:00",
    trusted: false,
    current,
    sessions: 1,
});

const here = session("here", true);
const there = session("there");
const thisDevice = device("device-here", true);
const otherDevice = device("device-there");

const json = (status: number, data: Record<string, unknown> = {}) =>
    new Response(status === 204 ? null : JSON.stringify(data), { status });
const confirmationRequired = () => json(423, { message: "Confirm.", page: "confirm" });

/** What the server holds, and its answers to the deletes, in order. */
let server: { sessions: Session[]; devices: Device[]; deletes: Array<() => Response> };
let requests: string[];
let access: AccountAccess;

const lists = () => ({ sessions: access.sessions.items, devices: access.devices.items });
const deletes = () => requests.filter((request) => request.startsWith("DELETE"));
const reads = () => requests.filter((request) => request.startsWith("GET"));

beforeEach(() => {
    server = { sessions: [here, there], devices: [thisDevice, otherDevice], deletes: [] };
    requests = [];
    access = LOADING_ACCESS;

    vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
        requests.push(`${init.method} ${url}`);

        if (init.method === "DELETE") {
            return server.deletes.shift()!();
        }

        return url === "/user/sessions"
            ? json(200, { sessions: server.sessions })
            : json(200, { devices: server.devices });
    });
});

afterEach(() => vi.unstubAllGlobals());

/** The page after it loaded, with the confirmation dialog answered by `confirm`. */
async function page(confirm: () => Promise<void> = () => Promise.reject(new Error("Unexpected."))) {
    const { refresh } = createAccountAccess((changed) => (access = changed));
    const onEnded = vi.fn<(message: string) => void>();
    const leave = vi.fn<(url: string) => void>();
    const failed = vi.fn<(reason: string | null) => void>();

    // As useConfirmedAction() does: null when nothing was ended.
    const run = async (route: ConfirmedRoute) => {
        try {
            const answer = await sendConfirmed(route, undefined, confirm);

            if (answer.ok) {
                return answer;
            }

            failed(answer.message);
        } catch (caught) {
            failed((caught as Error).message);
        }

        return null;
    };

    await refresh();
    requests = [];

    return {
        onEnded,
        leave,
        failed,
        refresh,
        end: (target: AccessTarget) => endAccess(target, { run, onEnded, refresh, leave }),
    };
}

describe("createAccountAccess", () => {
    it("loads the sessions and the devices", async () => {
        const seen: AccountAccess[] = [];
        await createAccountAccess((changed) => seen.push((access = changed))).refresh();

        expect(seen[0]).toEqual(LOADING_ACCESS);
        expect(access).toEqual({
            sessions: { items: [here, there], loading: false, error: null },
            devices: { items: [thisDevice, otherDevice], loading: false, error: null },
        });
    });

    it("shows one list when the other can't be loaded", async () => {
        vi.stubGlobal("fetch", async (url: string) =>
            url === "/user/sessions" ? json(500) : json(200, { devices: [thisDevice] }),
        );
        await createAccountAccess((changed) => (access = changed)).refresh();

        expect(access.sessions).toMatchObject({ items: null, loading: false });
        expect(access.sessions.error).toContain("couldn't load your sessions");
        expect(access.devices).toEqual({ items: [thisDevice], loading: false, error: null });
    });

    it("keeps the lists when refreshing them fails, and recovers", async () => {
        const { refresh } = await page();
        const before = lists();
        const { fetch } = globalThis;

        vi.stubGlobal("fetch", () => Promise.reject(new TypeError("Failed to fetch")));
        await refresh();
        expect(lists()).toEqual(before);
        expect(access.sessions.error).toContain("may be out of date");
        expect(access.devices.error).toContain("may be out of date");

        vi.stubGlobal("fetch", fetch);
        await refresh();
        expect(access.sessions.error).toBeNull();
        expect(access.devices.error).toBeNull();
    });

    it("ignores an answer that a newer one overtook", async () => {
        const answers: Array<(sessions: Session[]) => void> = [];
        vi.stubGlobal("fetch", (url: string) =>
            url === "/user/sessions"
                ? new Promise((resolve) =>
                      answers.push((sessions) => resolve(json(200, { sessions }))),
                  )
                : Promise.resolve(json(200, { devices: [] })),
        );
        const { refresh } = createAccountAccess((changed) => (access = changed));
        const older = refresh();
        const newer = refresh();

        answers[1]([here]);
        await newer;
        answers[0]([here, there]);
        await older;

        expect(access.sessions.items).toEqual([here]);
    });
});

describe("endAccess", () => {
    const succeeds = (status: string, change: () => void) => () => {
        change();

        return json(200, { status, message: `Done: ${status}.` });
    };

    it("ends one session and reads the lists again", async () => {
        const { end, onEnded, leave } = await page();
        server.deletes = [succeeds("session-revoked", () => (server.sessions = [here]))];

        await end({ type: "session", session: there });

        expect(requests).toEqual([
            "DELETE /user/sessions/there",
            "GET /user/sessions",
            "GET /user/devices",
        ]);
        expect(access.sessions.items).toEqual([here]);
        expect(onEnded).toHaveBeenCalledExactlyOnceWith("Done: session-revoked.");
        expect(leave).not.toHaveBeenCalled();
    });

    it("ends all other sessions and stays on the page", async () => {
        const { end, leave } = await page();
        server.deletes = [succeeds("sessions-revoked", () => (server.sessions = [here]))];

        await end({ type: "other-sessions" });

        expect(deletes()).toEqual(["DELETE /user/sessions"]);
        expect(access.sessions.items).toEqual([here]);
        expect(leave).not.toHaveBeenCalled();
    });

    it("forgets a device and drops its sessions from the page", async () => {
        const { end, leave } = await page();
        server.deletes = [
            succeeds("device-revoked", () => {
                server.sessions = [here];
                server.devices = [thisDevice];
            }),
        ];

        await end({ type: "device", device: otherDevice });

        expect(deletes()).toEqual(["DELETE /user/devices/device-there"]);
        expect(lists()).toEqual({ sessions: [here], devices: [thisDevice] });
        expect(leave).not.toHaveBeenCalled();
    });

    it("goes to the login page after ending the current session", async () => {
        const { end, leave, onEnded } = await page();
        server.deletes = [() => json(204)];

        await end({ type: "session", session: here });

        expect(leave).toHaveBeenCalledExactlyOnceWith("/login");
        expect(onEnded).not.toHaveBeenCalled();
        expect(reads()).toEqual([]);
    });

    it("goes where Keyring says after forgetting the current device", async () => {
        const { end, leave } = await page();
        server.deletes = [
            () =>
                json(200, {
                    status: "device-revoked",
                    page: "login",
                    redirect: "https://app.test/login",
                }),
        ];

        await end({ type: "device", device: thisDevice });

        expect(leave).toHaveBeenCalledExactlyOnceWith("https://app.test/login");
        expect(reads()).toEqual([]);
    });

    it.each([
        ["a missing session", 404, { type: "session", session: there }],
        ["too many requests", 429, { type: "other-sessions" }],
        ["a server error", 500, { type: "device", device: otherDevice }],
    ] satisfies Array<[string, number, AccessTarget]>)(
        "leaves the lists alone after %s",
        async (_reason, status, target) => {
            const { end, failed, onEnded, leave } = await page();
            const before = access;
            server.deletes = [() => json(status, { message: "No." })];

            await end(target);

            expect(failed).toHaveBeenCalledExactlyOnceWith("No.");
            expect(access).toBe(before);
            expect(reads()).toEqual([]);
            expect(onEnded).not.toHaveBeenCalled();
            expect(leave).not.toHaveBeenCalled();
        },
    );

    it("asks a stale session to confirm, then ends access once", async () => {
        const onOpenChange = vi.fn<(open: boolean) => void>();
        const gate = createConfirmationGate(onOpenChange);
        const { end, onEnded } = await page(gate.request);
        server.deletes = [
            confirmationRequired,
            succeeds("session-revoked", () => (server.sessions = [here])),
        ];

        const ending = end({ type: "session", session: there });
        await vi.waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(true));
        expect(server.sessions).toEqual([here, there]);

        gate.answered({ status: "authenticated", page: null, httpStatus: null, answer: {} });
        await ending;

        expect(deletes()).toEqual(["DELETE /user/sessions/there", "DELETE /user/sessions/there"]);
        expect(server.deletes).toEqual([]);
        expect(access.sessions.items).toEqual([here]);
        expect(onEnded).toHaveBeenCalledTimes(1);
    });

    it.each([
        { type: "session", session: there },
        { type: "other-sessions" },
        { type: "device", device: otherDevice },
    ] satisfies AccessTarget[])("changes nothing when cancelled: $type", async (target) => {
        const onOpenChange = vi.fn<(open: boolean) => void>();
        const gate = createConfirmationGate(onOpenChange);
        const { end, failed, onEnded } = await page(gate.request);
        const before = access;
        server.deletes = [confirmationRequired];

        const ending = end(target);
        await vi.waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(true));
        gate.cancel();
        await ending;

        expect(deletes()).toHaveLength(1);
        expect(access).toBe(before);
        expect(reads()).toEqual([]);
        expect(onEnded).not.toHaveBeenCalled();
        expect(failed).toHaveBeenCalledExactlyOnceWith(
            "You cancelled the confirmation, so nothing was changed.",
        );
    });
});

describe("timeAgo", () => {
    const now = Date.parse("2026-01-01T12:00:00+00:00");

    it.each([
        ["2026-01-01T12:00:30+00:00", "just now"],
        ["2026-01-01T11:59:30+00:00", "just now"],
        ["2026-01-01T11:55:00+00:00", "5 minutes ago"],
        ["2026-01-01T13:00:00+02:00", "1 hour ago"],
        ["2025-12-29T12:00:00+00:00", "3 days ago"],
    ])("reads %s as %s", (date, expected) => {
        expect(timeAgo(date, now)).toBe(expected);
    });
});
