import { Head } from "@inertiajs/react";
import SecurityController from "@/actions/App/Http/Controllers/Settings/SecurityController";
import ManageAccess from "@/components/manage-access";
import ManageAuthenticators, {
    type Props as ManageAuthenticatorsProps,
} from "@/components/manage-authenticators";
import UpdatePassword from "@/components/update-password";

type Props = ManageAuthenticatorsProps & {
    asksCurrentPassword: boolean;
    minimumPasswordLength: number;
};

export default function Security({
    authenticators,
    hasPassword,
    asksCurrentPassword,
    asksPasswordToAdd,
    minimumPasswordLength,
}: Props) {
    return (
        <>
            <Head title="Security settings" />

            <h1 className="sr-only">Security settings</h1>

            <UpdatePassword
                hasPassword={hasPassword}
                asksCurrentPassword={asksCurrentPassword}
                minimumLength={minimumPasswordLength}
            />

            <ManageAuthenticators
                authenticators={authenticators}
                hasPassword={hasPassword}
                asksPasswordToAdd={asksPasswordToAdd}
            />

            <ManageAccess />
        </>
    );
}

Security.layout = {
    breadcrumbs: [
        {
            title: "Security settings",
            href: SecurityController.edit(),
        },
    ],
};
