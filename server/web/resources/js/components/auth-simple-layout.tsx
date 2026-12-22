import AppLogoIcon from "@/components/app-logo-icon";
import { Toaster } from "@/components/ui/sonner";
import type { AuthLayoutProps } from "@/types";

/** Hauzer's sign-in screens: a 400 px column on the canvas under the Operator tile. */
export default function AuthSimpleLayout({ children, title, description }: AuthLayoutProps) {
    return (
        <div className="flex min-h-svh flex-col items-center justify-center bg-sidebar p-4 sm:p-6 md:p-10">
            <div className="w-full max-w-[400px] p-2 sm:p-6">
                <div className="flex flex-col gap-7">
                    <div className="flex flex-col items-center gap-3.5">
                        <div className="flex size-10 items-center justify-center rounded-[var(--radius-lg)] bg-primary text-primary-foreground">
                            <AppLogoIcon aria-hidden="true" className="h-5 w-auto" />
                        </div>
                        <div className="space-y-1.5 text-center">
                            <h1 className="text-xl font-semibold tracking-tight">{title}</h1>
                            <p className="text-sm text-muted-foreground">{description}</p>
                        </div>
                    </div>
                    {children}
                    <Toaster position="bottom-center" />
                </div>
            </div>
        </div>
    );
}
