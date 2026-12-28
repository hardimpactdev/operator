<?php

declare(strict_types=1);

namespace Tests\Feature\Auth;

use Illuminate\Support\Facades\Crypt;
use Illuminate\Support\Str;
use Keyring\Testing\VirtualAuthenticator;
use ParagonIE\ConstantTime\Base64UrlSafe;
use Webauthn\AttestationStatement\AttestationStatementSupportManager;
use Webauthn\AuthenticatorAttestationResponse;
use Webauthn\CredentialRecord;
use Webauthn\Denormalizer\WebauthnSerializerFactory;
use Webauthn\PublicKeyCredential;
use Webauthn\TrustPath\EmptyTrustPath;

/** Synthetic rows as the release before Keyring wrote them (Fortify's columns, laravel/passkeys' table). */
final class LegacySignInMethods
{
    /**
     * The `users` columns of a user with an authenticator app.
     *
     * @param  list<string>  $recoveryCodes
     * @return array{two_factor_secret: string, two_factor_recovery_codes: string, two_factor_confirmed_at: string|null}
     */
    public static function authenticatorApp(string $secret, array $recoveryCodes, bool $confirmed = true): array
    {
        return [
            'two_factor_secret' => Crypt::encrypt($secret),
            'two_factor_recovery_codes' => Crypt::encrypt(json_encode($recoveryCodes, JSON_THROW_ON_ERROR)),
            'two_factor_confirmed_at' => $confirmed ? now()->subMonth()->toDateTimeString() : null,
        ];
    }

    /** @return list<string> Eight codes in Fortify's format. */
    public static function recoveryCodes(): array
    {
        return array_map(fn (): string => Str::random(10).'-'.Str::random(10), range(1, 8));
    }

    /**
     * A `passkeys` row for a key registered with laravel/passkeys. The key answers with it afterwards.
     *
     * @return array<string, mixed>
     */
    public static function passkey(int $userId, VirtualAuthenticator $key, string $name = 'Old laptop'): array
    {
        $serializer = (new WebauthnSerializerFactory(AttestationStatementSupportManager::create()))->create();
        $registered = $serializer->deserialize(json_encode($key->register([
            'user' => ['id' => Base64UrlSafe::encodeUnpadded(hash('sha256', "user {$userId}", binary: true))],
            'challenge' => Base64UrlSafe::encodeUnpadded(random_bytes(32)),
            'rp' => ['id' => 'localhost'],
        ]), JSON_THROW_ON_ERROR), PublicKeyCredential::class, 'json');
        assert($registered->response instanceof AuthenticatorAttestationResponse);
        $data = $registered->response->attestationObject->authData;
        $credential = $data->attestedCredentialData ?? throw new \LogicException('The key registered no credential.');

        return [
            'user_id' => $userId,
            'name' => $name,
            'credential_id' => Base64UrlSafe::encodeUnpadded($credential->credentialId),
            'credential' => $serializer->serialize(CredentialRecord::create(
                $credential->credentialId,
                'public-key',
                ['internal'],
                'none',
                EmptyTrustPath::create(),
                $credential->aaguid,
                (string) $credential->credentialPublicKey,
                hash('sha256', "user {$userId}", binary: true),
                $data->signCount,
                uvInitialized: true,
            ), 'json'),
            'last_used_at' => now()->subDay()->toDateTimeString(),
            'created_at' => now()->subMonth()->toDateTimeString(),
            'updated_at' => now()->subDay()->toDateTimeString(),
        ];
    }
}
