import { ServerCrash } from "lucide-react";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";

export function EngineError({ message }: { message: string | null }) {
    if (!message) return null;

    return (
        <Alert variant="destructive">
            <ServerCrash />
            <AlertTitle>The engine is not reachable</AlertTitle>
            <AlertDescription>
                {message} Dictation does not depend on this page; check the engine process.
            </AlertDescription>
        </Alert>
    );
}
