import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import {
    type AccountAccess,
    type Device,
    LOADING_ACCESS,
    type Session,
} from "@/lib/account-access";
import { AccessLists, describeEnding } from "./manage-access";

const session: Session = {
    id: "there",
    name: "Firefox on Linux",
    ip: "203.0.113.7",
    device: "device-there",
    remembered: false,
    signedInAt: "2026-01-01T09:00:00+00:00",
    lastActiveAt: "2026-01-01T10:00:00+00:00",
    expiresAt: "2026-02-01T09:00:00+00:00",
    current: false,
    impersonated: false,
    impersonator: null,
};
const currentSession: Session = { ...session, id: "here", name: "Safari on macOS", current: true };

const device: Device = {
    id: "device-there",
    name: "Firefox on Linux",
    description: "Firefox on Linux near Leeds",
    ip: "203.0.113.7",
    lastActiveAt: "2026-01-01T10:00:00+00:00",
    trusted: true,
    current: false,
    sessions: 2,
};

const loaded = (sessions: Session[], devices: Device[]): AccountAccess => ({
    sessions: { items: sessions, loading: false, error: null },
    devices: { items: devices, loading: false, error: null },
});

// Rendered as the server does.
const render = (access: AccountAccess, failures?: { sessions?: string; devices?: string }) =>
    renderToStaticMarkup(
        <AccessLists access={access} failures={failures} onEnd={() => {}} onRetry={() => {}} />,
    );
const rows = (html: string, test: string) =>
    html.split("<li").filter((row) => row.includes(`data-test="${test}"`));

describe("AccessLists", () => {
    it("says that it's loading", () => {
        const html = render(LOADING_ACCESS);

        expect(html).toContain('aria-label="Loading active sessions"');
        expect(html).toContain('aria-label="Loading trusted and known browsers"');
        expect(html).not.toContain("end-other-sessions-button");
    });

    it("marks only the current session", () => {
        const [first, second] = rows(render(loaded([currentSession, session], [])), "session");

        expect(first).toContain("Safari on macOS");
        expect(first).toContain("Current session");
        expect(second).toContain("Firefox on Linux");
        expect(second).toContain("203.0.113.7");
        expect(second).not.toContain("Current session");
    });

    it("offers to end the other sessions only when there are any", () => {
        expect(render(loaded([currentSession, session], []))).toContain("End all other sessions");
        expect(render(loaded([currentSession], []))).not.toContain("End all other sessions");
    });

    it("shows a device with its location, trust and sessions", () => {
        const [row] = rows(render(loaded([], [device])), "device");

        expect(row).toContain("Firefox on Linux near Leeds");
        expect(row).toContain("Trusted");
        expect(row).toContain("2 active sessions");
        expect(row).not.toContain("This device");
    });

    it("says when a list is empty", () => {
        const html = render(loaded([], []));

        expect(html).toContain("You have no active sessions.");
        expect(html).toContain("We don&#x27;t remember any browsers.");
    });

    it("shows why a list didn't load, with a way to try again", () => {
        const failed = { items: null, loading: false, error: "Not loaded." };
        const html = render({ sessions: failed, devices: failed });

        expect(html.match(/Not loaded\./g)).toHaveLength(2);
        expect(html.match(/Try again/g)).toHaveLength(2);
        expect(html).not.toContain("You have no active sessions.");
    });

    it("keeps the lists beside the reason nothing was ended", () => {
        const html = render(loaded([currentSession, session], [device]), {
            devices: "Too many requests.",
        });

        expect(rows(html, "session")).toHaveLength(2);
        expect(rows(html, "device")).toHaveLength(1);
        expect(html).toContain("Too many requests.");
    });
});

describe("describeEnding", () => {
    it("says that forgetting a device ends its sessions", () => {
        const { title, description } = describeEnding({ type: "device", device });

        expect(title).toBe("Forget Firefox on Linux near Leeds?");
        expect(description).toContain("ends all sessions in this browser");
        expect(description).not.toContain("login page");
    });

    it("says when the user will be signed out here", () => {
        const targets = [
            { type: "session", session: currentSession },
            { type: "device", device: { ...device, current: true } },
        ] as const;

        for (const target of targets) {
            expect(describeEnding(target).description).toContain("taken to the login page");
        }

        expect(describeEnding({ type: "session", session }).description).not.toContain("login");
    });
});
