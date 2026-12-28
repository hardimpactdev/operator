import { afterEach, describe, expect, it, vi } from "vitest";
import { ConfirmationError, createConfirmationGate, sendConfirmed } from "./confirm-action";

const route = { url: "/user/password", method: "put" };
const body = { current_password: "old", password: "new" };

const json = (status: number, data: Record<string, unknown> = {}) =>
    new Response(JSON.stringify(data), { status });
const confirmationRequired = () =>
    json(423, { message: "Confirm.", page: "confirm", redirect: "https://app.test/confirm" });

function answerWith(...responses: Response[]) {
    const fetch = vi.fn<typeof globalThis.fetch>();
    responses.forEach((response) => fetch.mockResolvedValueOnce(response));
    vi.stubGlobal("fetch", fetch);

    return fetch;
}

const sent = (fetch: ReturnType<typeof answerWith>) =>
    fetch.mock.calls.map(([url, init]) => [url, init?.method, init?.body]);
const original = ["/user/password", "PUT", JSON.stringify(body)];

afterEach(() => vi.unstubAllGlobals());

describe("sendConfirmed", () => {
    it("sends a request that needs no confirmation once", async () => {
        const fetch = answerWith(json(200, { status: "password-updated" }));
        const confirm = vi.fn<() => Promise<void>>();

        await expect(sendConfirmed(route, body, confirm)).resolves.toMatchObject({ ok: true });

        expect(sent(fetch)).toEqual([original]);
        expect(confirm).not.toHaveBeenCalled();
    });

    it("confirms once after a 423 and retries with the same method and body", async () => {
        const fetch = answerWith(confirmationRequired(), json(200, { status: "password-updated" }));
        const confirm = vi.fn<() => Promise<void>>().mockResolvedValue(undefined);

        await expect(sendConfirmed(route, body, confirm)).resolves.toMatchObject({
            ok: true,
            data: { status: "password-updated" },
        });

        expect(sent(fetch)).toEqual([original, original]);
        expect(confirm).toHaveBeenCalledTimes(1);
    });

    it("stops at a second 423", async () => {
        const fetch = answerWith(confirmationRequired(), confirmationRequired());
        const confirm = vi.fn<() => Promise<void>>().mockResolvedValue(undefined);

        await expect(sendConfirmed(route, body, confirm)).rejects.toMatchObject({
            reason: "still-required",
        });

        expect(fetch).toHaveBeenCalledTimes(2);
        expect(confirm).toHaveBeenCalledTimes(1);
    });

    it.each(["cancelled", "expired"] as const)("does not retry when %s", async (reason) => {
        const fetch = answerWith(confirmationRequired());

        await expect(
            sendConfirmed(route, body, () => Promise.reject(new ConfirmationError(reason))),
        ).rejects.toMatchObject({ reason });

        expect(fetch).toHaveBeenCalledTimes(1);
    });

    it("ends a 403 cannot-confirm without asking or retrying", async () => {
        const fetch = answerWith(json(403, { status: "cannot-confirm", message: "Not possible." }));
        const confirm = vi.fn<() => Promise<void>>();

        await expect(sendConfirmed(route, body, confirm)).rejects.toMatchObject({
            reason: "cannot-confirm",
            message: "Not possible.",
        });

        expect(fetch).toHaveBeenCalledTimes(1);
        expect(confirm).not.toHaveBeenCalled();
    });

    it("hands back validation errors, also after confirming", async () => {
        const fetch = answerWith(
            confirmationRequired(),
            json(422, { message: "Invalid.", errors: { password: ["Too short."] } }),
        );

        await expect(sendConfirmed(route, body, () => Promise.resolve())).resolves.toMatchObject({
            ok: false,
            errors: { password: "Too short." },
        });

        expect(fetch).toHaveBeenCalledTimes(2);
    });
});

describe("createConfirmationGate", () => {
    const destination = { status: null, page: null, httpStatus: null, answer: {} };

    it("opens once for requests that wait together", async () => {
        const onOpenChange = vi.fn<(open: boolean) => void>();
        const gate = createConfirmationGate(onOpenChange);
        const waiting = Promise.all([gate.request(), gate.request()]);

        gate.showing("2026-01-01T00:10:00+00:00");
        gate.answered({ ...destination, status: "authenticated" });

        await waiting;
        expect(onOpenChange.mock.calls).toEqual([[true], [false]]);
    });

    it("cancels when the dialog is closed, and ignores what comes after", async () => {
        const gate = createConfirmationGate(() => {});
        const waiting = gate.request();

        gate.cancel();
        gate.answered({ ...destination, status: "authenticated" });

        await expect(waiting).rejects.toMatchObject({ reason: "cancelled" });
    });

    it("expires when Keyring replaces the attempt, not when it asks for another factor", async () => {
        const gate = createConfirmationGate(() => {});
        const waiting = gate.request();
        const settled = vi.fn<() => void>();
        waiting.catch(settled);

        gate.showing("2026-01-01T00:10:00+00:00");
        gate.showing("2026-01-01T00:10:00+00:00");
        await Promise.resolve();
        expect(settled).not.toHaveBeenCalled();

        gate.showing("2026-01-01T00:20:00+00:00");
        await expect(waiting).rejects.toMatchObject({ reason: "expired" });
    });

    it("can be asked again after it ended", async () => {
        const gate = createConfirmationGate(() => {});
        const first = gate.request();
        gate.showing("2026-01-01T00:10:00+00:00");
        gate.cancel();
        await expect(first).rejects.toBeInstanceOf(ConfirmationError);

        const second = gate.request();
        gate.showing("2026-01-01T00:20:00+00:00");
        gate.answered({ ...destination, status: "authenticated" });
        await expect(second).resolves.toBeUndefined();
    });

    it("ends when the session is gone", async () => {
        const gate = createConfirmationGate(() => {});
        const waiting = gate.request();

        gate.answered({ ...destination, page: "login", httpStatus: 401 });

        await expect(waiting).rejects.toMatchObject({ reason: "signed-out" });
    });
});
