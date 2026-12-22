export const PASSWORD_CONFIRMATION_REQUIRED = "Password confirmation required.";
export const TWO_FACTOR_CONFIRMATION_REQUIRED = "Two factor authentication required.";

export type ConfirmationType = "password" | "two-factor";

type ProtectedAction<T> = () => Promise<T>;
type ConfirmAction = (type: ConfirmationType) => Promise<void>;

export const getRequiredConfirmationType = (error: unknown): ConfirmationType | null => {
    if (!(error instanceof Error)) {
        return null;
    }

    if (error.message === PASSWORD_CONFIRMATION_REQUIRED) {
        return "password";
    }

    if (error.message === TWO_FACTOR_CONFIRMATION_REQUIRED) {
        return "two-factor";
    }

    return null;
};

export async function runConfirmAction<T>(
    action: ProtectedAction<T>,
    confirmAction: ConfirmAction,
): Promise<T> {
    try {
        return await action();
    } catch (error) {
        const confirmationType = getRequiredConfirmationType(error);

        if (!confirmationType) {
            throw error;
        }

        await confirmAction(confirmationType);

        return action();
    }
}
