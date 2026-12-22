import { useSyncExternalStore } from "react";

const MOBILE_BREAKPOINT = 1024;
const PHONE_BREAKPOINT = 640;

const mql =
    typeof window === "undefined"
        ? undefined
        : window.matchMedia(`(max-width: ${MOBILE_BREAKPOINT - 1}px)`);
const phoneMql =
    typeof window === "undefined"
        ? undefined
        : window.matchMedia(`(max-width: ${PHONE_BREAKPOINT - 1}px)`);

function mediaQueryListener(callback: (event: MediaQueryListEvent) => void) {
    if (!mql) {
        return () => {};
    }

    mql.addEventListener("change", callback);

    return () => {
        mql.removeEventListener("change", callback);
    };
}

function isSmallerThanBreakpoint(): boolean {
    return mql?.matches ?? false;
}

function getServerSnapshot(): boolean {
    return false;
}

export function useIsMobile(): boolean {
    return useSyncExternalStore(mediaQueryListener, isSmallerThanBreakpoint, getServerSnapshot);
}

function phoneMediaQueryListener(callback: (event: MediaQueryListEvent) => void) {
    if (!phoneMql) {
        return () => {};
    }

    phoneMql.addEventListener("change", callback);

    return () => {
        phoneMql.removeEventListener("change", callback);
    };
}

function isSmallerThanPhoneBreakpoint(): boolean {
    return phoneMql?.matches ?? false;
}

export function useIsPhone(): boolean {
    return useSyncExternalStore(
        phoneMediaQueryListener,
        isSmallerThanPhoneBreakpoint,
        getServerSnapshot,
    );
}
