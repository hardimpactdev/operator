import type { ChallengeProps } from "@keyringjs/keyring";
import { useChallenge } from "@keyringjs/keyring/react";
import { Head } from "@inertiajs/react";
import { ChallengeFactor, challengeFactors } from "@/components/challenge-factors";

export default function Challenge(props: ChallengeProps) {
    const challenge = useChallenge(props, challengeFactors);

    return (
        <>
            <Head title="Two-factor authentication" />
            <ChallengeFactor challenge={challenge} />
        </>
    );
}

Challenge.layout = {
    title: "Two-factor authentication",
    description: "Use one of your other sign-in methods to finish logging in",
};
