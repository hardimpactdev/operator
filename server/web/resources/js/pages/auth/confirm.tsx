import type { ChallengeProps } from "@keyringjs/keyring";
import { useChallenge } from "@keyringjs/keyring/react";
import { Head } from "@inertiajs/react";
import { ChallengeFactor, challengeFactors } from "@/components/challenge-factors";

export default function Confirm(props: ChallengeProps) {
    const challenge = useChallenge(props, challengeFactors);

    return (
        <>
            <Head title="Confirm it's you" />
            <ChallengeFactor challenge={challenge} />
        </>
    );
}

Confirm.layout = {
    title: "Confirm it's you",
    description: "Please confirm it's you before continuing",
};
