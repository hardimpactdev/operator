import { json, KeyringRequestError, listSessions, type Session } from "@keyringjs/keyring";
import type { Answer } from "@keyringjs/keyring/headless";
import type { ConfirmedRoute } from "@/lib/confirm-action";
import { login } from "@/routes";
import { destroy as forgetDevice, index as devicesIndex } from "@/routes/keyring/devices";
import { destroy as endSession, destroyOthers } from "@/routes/keyring/sessions";

export type { Session };

/** A browser the user signed in from, as `GET /user/devices` returns it. */
export type Device = {
    id: string;
    name: string | null;
    /** The name, with the location when Keyring knows it. */
    description: string;
    ip: string | null;
    lastActiveAt: string | null;
    trusted: boolean;
    current: boolean;
    /** How many sessions are on it. */
    sessions: number;
};

/** `items` is null until they have loaded once, and survives a failed refresh. */
export type AccessList<T> = {
    items: T[] | null;
    loading: boolean;
    error: string | null;
};

export type AccountAccess = {
    sessions: AccessList<Session>;
    devices: AccessList<Device>;
};

export const LOADING_ACCESS: AccountAccess = {
    sessions: { items: null, loading: true, error: null },
    devices: { items: null, loading: true, error: null },
};

/** The list as it is after reading it again. A failure keeps the items it had. */
async function readList<T>(
    list: AccessList<T>,
    what: string,
    read: () => Promise<T[]>,
): Promise<AccessList<T>> {
    try {
        return { items: await read(), loading: false, error: null };
    } catch (caught) {
        let error = `We couldn't load your ${what}. Check your connection and try again.`;

        if (caught instanceof KeyringRequestError && caught.status === 401) {
            error = "You've been signed out. Please sign in again.";
        } else if (list.items !== null) {
            error = `We couldn't refresh your ${what}, so this list may be out of date.`;
        }

        return { ...list, loading: false, error };
    }
}

const listDevices = async () =>
    (await json<{ devices: Device[] }>("GET", devicesIndex.url())).devices;

/** Reads the user's sessions and devices. One failing leaves the other alone. */
export function createAccountAccess(onChange: (access: AccountAccess) => void) {
    let access = LOADING_ACCESS;
    let latest = 0;

    return {
        async refresh(): Promise<void> {
            const attempt = ++latest;

            const update = (changed: Partial<AccountAccess>) => {
                // An older answer must not bring back what a newer one left out.
                if (attempt === latest) {
                    access = { ...access, ...changed };
                    onChange(access);
                }
            };

            update({
                sessions: { ...access.sessions, loading: true },
                devices: { ...access.devices, loading: true },
            });

            await Promise.all([
                readList(access.sessions, "sessions", listSessions).then((sessions) =>
                    update({ sessions }),
                ),
                readList(access.devices, "browsers", listDevices).then((devices) =>
                    update({ devices }),
                ),
            ]);
        },
    };
}

/** What the user wants to end. */
export type AccessTarget =
    | { type: "session"; session: Session }
    | { type: "other-sessions" }
    | { type: "device"; device: Device };

function routeTo(target: AccessTarget): ConfirmedRoute {
    switch (target.type) {
        case "session":
            return endSession(target.session.id);
        case "other-sessions":
            return destroyOthers();
        case "device":
            return forgetDevice(target.device.id);
    }
}

type Handlers = {
    /** Sends the request, confirming it if needed. Null when nothing was ended. */
    run: (route: ConfirmedRoute) => Promise<Answer | null>;
    onEnded: (message: string) => void;
    refresh: () => Promise<void>;
    leave: (url: string) => void;
};

/**
 * End a session or forget a device. Afterwards the lists are read again,
 * unless this session was among what ended: then it goes to the login page.
 */
export async function endAccess(
    target: AccessTarget,
    { run, onEnded, refresh, leave }: Handlers,
): Promise<void> {
    const answer = await run(routeTo(target));

    if (!answer) {
        return;
    }

    // Forgetting a device says where to go when it took this session with it.
    // Ending the current session is answered with an empty 204.
    const endedHere = target.type === "session" && target.session.current;
    const redirect = answer.data.redirect ?? (endedHere ? login.url() : null);

    if (redirect) {
        leave(redirect);

        return;
    }

    // Keyring calls a browser a device, which here is a paired Operator app.
    onEnded(target.type === "device" ? "That browser has been signed out." : answer.data.message);
    await refresh();
}

const UNITS: Array<[Intl.RelativeTimeFormatUnit, number]> = [
    ["year", 31_536_000],
    ["month", 2_592_000],
    ["day", 86_400],
    ["hour", 3_600],
    ["minute", 60],
];

/** "5 minutes ago". Keyring records activity to the minute, so nothing finer. */
export function timeAgo(date: string, now: number = Date.now()): string {
    const seconds = Math.max(0, (now - Date.parse(date)) / 1000);
    const unit = UNITS.find(([, size]) => seconds >= size);

    return unit
        ? new Intl.RelativeTimeFormat("en").format(-Math.floor(seconds / unit[1]), unit[0])
        : "just now";
}
