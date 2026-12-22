import { Check, Copy } from "lucide-react";
import { useState } from "react";
import { Button } from "@/components/ui/button";

/**
 * The clipboard API exists only in secure contexts, and the server is often reached over plain
 * HTTP on a LAN or WireGuard address; there a hidden text field and the copy command do it. The
 * field goes next to the button, so a dialog's focus trap keeps it.
 */
async function copyText(value: string, near: HTMLElement): Promise<void> {
    if (window.isSecureContext && navigator.clipboard) {
        return navigator.clipboard.writeText(value);
    }
    const field = document.createElement("textarea");
    field.value = value;
    field.readOnly = true;
    field.style.position = "fixed";
    field.style.opacity = "0";
    near.after(field);
    field.select();
    const copied = document.execCommand("copy");
    field.remove();
    near.focus();
    if (!copied) {
        throw new Error("Copy failed");
    }
}

export function CopyButton({ value, label = "Copy" }: { value: string; label?: string }) {
    const [copied, setCopied] = useState(false);

    return (
        <Button
            type="button"
            variant="ghost"
            size="sm"
            onClick={(event) => {
                void copyText(value, event.currentTarget).then(() => {
                    setCopied(true);
                    setTimeout(() => setCopied(false), 1500);
                });
            }}
        >
            {copied ? <Check /> : <Copy />}
            {copied ? "Copied" : label}
        </Button>
    );
}
