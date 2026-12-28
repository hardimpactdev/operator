import { router } from "@inertiajs/react";
import { Globe, MonitorSmartphone } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { toast } from "sonner";
import { useConfirmedAction } from "@/components/action-confirmation-provider";
import Heading from "@/components/heading";
import InputError from "@/components/input-error";
import TextLink from "@/components/text-link";
import { Button } from "@/components/ui/button";
import {
    Dialog,
    DialogClose,
    DialogContent,
    DialogDescription,
    DialogFooter,
    DialogHeader,
    DialogTitle,
} from "@/components/ui/dialog";
import { Spinner } from "@/components/ui/spinner";
import {
    type AccessList,
    type AccessTarget,
    type AccountAccess,
    createAccountAccess,
    type Device,
    endAccess,
    LOADING_ACCESS,
    type Session,
    timeAgo,
} from "@/lib/account-access";
import { index as pairedDevices } from "@/routes/devices";

const nameOf = (session: Session): string =>
    session.impersonated
        ? `${session.impersonator?.name ?? "Someone else"}, signed in as you`
        : (session.name ?? "Unknown browser");

/** What ending it does, which the user reads before anything is sent. */
export function describeEnding(target: AccessTarget): {
    title: string;
    description: string;
    button: string;
} {
    switch (target.type) {
        case "session":
            return target.session.current
                ? {
                      title: "End your current session?",
                      description: "You'll be signed out here and taken to the login page.",
                      button: "End session",
                  }
                : {
                      title: "End this session?",
                      description: `${nameOf(target.session)} will be signed out.`,
                      button: "End session",
                  };
        case "other-sessions":
            return {
                title: "End all other sessions?",
                description:
                    "You'll be signed out in every browser except this one, and your other browsers will no longer be trusted. The Operator apps on your paired devices stay signed in.",
                button: "End other sessions",
            };
        case "device":
            return {
                title: `Forget ${target.device.description}?`,
                description: [
                    "This also ends all sessions in this browser, and it will no longer be trusted.",
                    ...(target.device.current
                        ? [
                              "It's the browser you're using now, so you'll be signed out and taken to the login page.",
                          ]
                        : []),
                ].join(" "),
                button: "Forget browser",
            };
    }
}

function Badge({ children }: { children: ReactNode }) {
    return (
        <span className="rounded-md bg-muted px-1.5 py-0.5 text-xs font-medium text-muted-foreground">
            {children}
        </span>
    );
}

function Item({
    icon,
    name,
    badges,
    details,
    action,
    test,
}: {
    icon: ReactNode;
    name: string;
    badges: Array<string | false>;
    details: Array<string | false | null>;
    action: ReactNode;
    test: string;
}) {
    return (
        <li
            className="flex items-center justify-between gap-4 border-b p-4 last:border-b-0"
            data-test={test}
        >
            <div className="flex min-w-0 items-center gap-4">
                <div className="flex size-10 shrink-0 items-center justify-center rounded-xl bg-muted text-muted-foreground">
                    {icon}
                </div>
                <div className="min-w-0 space-y-1">
                    <p className="flex flex-wrap items-center gap-x-2 gap-y-1 font-medium tracking-tight">
                        {name}
                        {badges.map((badge) => badge && <Badge key={badge}>{badge}</Badge>)}
                    </p>
                    <p className="text-sm break-words text-muted-foreground">
                        {details.filter(Boolean).join(" / ")}
                    </p>
                </div>
            </div>
            {action}
        </li>
    );
}

function List<T>({
    list,
    empty,
    label,
    onRetry,
    children,
}: {
    list: AccessList<T>;
    empty: string;
    label: string;
    onRetry: () => void;
    children: (item: T) => ReactNode;
}) {
    return (
        <>
            {(list.items !== null || list.loading) && (
                <div
                    className="overflow-hidden rounded-xl border border-border"
                    aria-busy={list.loading}
                >
                    {list.items === null && (
                        <p className="flex items-center gap-2 p-4 text-sm text-muted-foreground">
                            <Spinner aria-label={`Loading ${label.toLowerCase()}`} />
                            Loading…
                        </p>
                    )}
                    {list.items?.length === 0 && (
                        <p className="p-4 text-sm text-muted-foreground">{empty}</p>
                    )}
                    {list.items !== null && list.items.length > 0 && (
                        <ul aria-label={label}>{list.items.map(children)}</ul>
                    )}
                </div>
            )}

            {list.error && (
                <div className="flex flex-wrap items-center gap-3">
                    <InputError role="alert" message={list.error} />
                    <Button
                        type="button"
                        variant="outline"
                        size="sm"
                        onClick={onRetry}
                        disabled={list.loading}
                    >
                        Try again
                    </Button>
                </div>
            )}
        </>
    );
}

type ListsProps = {
    access: AccountAccess;
    /** Why the last request for each list ended nothing. */
    failures?: { sessions?: string; devices?: string };
    busy?: boolean;
    onEnd: (target: AccessTarget) => void;
    onRetry: () => void;
};

export function AccessLists({ access, failures = {}, busy = false, onEnd, onRetry }: ListsProps) {
    const { sessions, devices } = access;
    const hasOtherSessions = sessions.items?.some(({ current }) => !current) ?? false;

    const endButton = (target: AccessTarget, text: string, name: string) => (
        <Button
            type="button"
            variant="ghost"
            size="sm"
            className="text-destructive hover:bg-destructive/10 hover:text-destructive"
            onClick={() => onEnd(target)}
            disabled={busy}
            aria-label={`${text} ${name}`}
        >
            {text}
        </Button>
    );

    return (
        <>
            <div className="space-y-6" data-test="sessions">
                <Heading
                    variant="small"
                    title="Active sessions"
                    description="Where you are signed in to this website. End any session you don't recognise."
                />
                <List
                    list={sessions}
                    label="Active sessions"
                    empty="You have no active sessions."
                    onRetry={onRetry}
                >
                    {(session) => (
                        <Item
                            key={session.id}
                            test="session"
                            icon={<MonitorSmartphone className="size-5" />}
                            name={nameOf(session)}
                            badges={[
                                session.current && "Current session",
                                session.remembered && "Remembered",
                            ]}
                            details={[
                                session.ip,
                                `Active ${timeAgo(session.lastActiveAt)}`,
                                `Signed in ${timeAgo(session.signedInAt)}`,
                            ]}
                            action={endButton({ type: "session", session }, "End", nameOf(session))}
                        />
                    )}
                </List>
                <InputError role="alert" message={failures.sessions} />
                {hasOtherSessions && (
                    <Button
                        type="button"
                        variant="outline"
                        onClick={() => onEnd({ type: "other-sessions" })}
                        disabled={busy}
                        data-test="end-other-sessions-button"
                    >
                        End all other sessions
                    </Button>
                )}
            </div>

            <div className="space-y-6" data-test="devices">
                <Heading
                    variant="small"
                    title="Trusted and known browsers"
                    description="Browsers you signed in from. A trusted one skips the second step. Forgetting one also ends its sessions."
                />
                <p className="text-[13.5px] text-muted-foreground">
                    Looking for the Operator app on your Mac or iPhone? See{" "}
                    <TextLink href={pairedDevices()}>Paired devices</TextLink>.
                </p>
                <List
                    list={devices}
                    label="Trusted and known browsers"
                    empty="We don't remember any browsers."
                    onRetry={onRetry}
                >
                    {(device: Device) => (
                        <Item
                            key={device.id}
                            test="device"
                            icon={<Globe className="size-5" />}
                            name={device.description}
                            badges={[device.current && "This browser", device.trusted && "Trusted"]}
                            details={[
                                device.ip,
                                device.lastActiveAt !== null &&
                                    `Active ${timeAgo(device.lastActiveAt)}`,
                                device.sessions === 1
                                    ? "1 active session"
                                    : `${device.sessions || "No"} active sessions`,
                            ]}
                            action={endButton(
                                { type: "device", device },
                                "Forget",
                                device.description,
                            )}
                        />
                    )}
                </List>
                <InputError role="alert" message={failures.devices} />
            </div>
        </>
    );
}

// What Keyring answers with a 404 for, which comes without a message.
const NOT_FOUND = "We couldn't end this. It may have ended already, so reload the page to check.";

export default function ManageAccess() {
    const action = useConfirmedAction();
    const [access, setAccess] = useState(LOADING_ACCESS);
    const [{ refresh }] = useState(() => createAccountAccess(setAccess));
    const [target, setTarget] = useState<AccessTarget | null>(null);
    const [open, setOpen] = useState(false);
    const [busy, setBusy] = useState(false);
    const ending = target && describeEnding(target);
    const failure =
        action.error === null ? Object.values(action.errors)[0] : action.error || NOT_FOUND;

    useEffect(() => {
        void refresh();

        // The rest of this page can sign other sessions out too, such as by
        // changing the password. It reloads the page's props when it did.
        return router.on("finish", ({ detail: { visit } }) => {
            if (visit.completed && visit.preserveState === true) {
                void refresh();
            }
        });
    }, [refresh]);

    const ask = (next: AccessTarget) => {
        action.reset();
        setTarget(next);
        setOpen(true);
    };

    const end = async () => {
        if (!target) {
            return;
        }

        // Make room for the confirmation dialog.
        setOpen(false);
        setBusy(true);

        await endAccess(target, {
            run: action.run,
            onEnded: (message) => toast.success(message),
            refresh,
            // In full, so nothing of the account stays in memory.
            leave: (url) => window.location.assign(url),
        });

        setBusy(false);
    };

    return (
        <>
            <AccessLists
                access={access}
                failures={{ [target?.type === "device" ? "devices" : "sessions"]: failure }}
                busy={busy}
                onEnd={ask}
                onRetry={() => void refresh()}
            />

            <Dialog open={open} onOpenChange={setOpen}>
                <DialogContent>
                    <DialogHeader>
                        <DialogTitle>{ending?.title}</DialogTitle>
                        <DialogDescription>
                            {ending?.description} We may ask you to confirm it's you first.
                        </DialogDescription>
                    </DialogHeader>
                    <DialogFooter>
                        <DialogClose render={<Button variant="secondary" />}>Cancel</DialogClose>
                        <Button
                            type="button"
                            variant="destructive"
                            onClick={end}
                            data-test="confirm-end-access-button"
                        >
                            {ending?.button}
                        </Button>
                    </DialogFooter>
                </DialogContent>
            </Dialog>
        </>
    );
}
