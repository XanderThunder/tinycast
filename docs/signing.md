# Signing

Every build, Debug and Release, signs with a **stable self-signed identity** called
`Tinycast Self-Signed`. Keeping the _same_ identity on every build is what makes macOS remember the
Accessibility permission across rebuilds; ad-hoc signing changes every build and macOS forgets the
grant. There is no Developer ID and no notarization: the app is built and installed on the same Mac.

## Create the identity (once)

Run these in a terminal. They generate a self-signed code-signing certificate and import it into your
login keychain:

```sh
# Keep the key files in a private temporary folder.
TC=$(mktemp -d)

# Generate a self-signed code-signing cert (10-year, codeSigning use).
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$TC/key.pem" -out "$TC/cert.pem" \
  -subj "/CN=Tinycast Self-Signed" \
  -addext "basicConstraints=critical,CA:false" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning"

# Bundle it as a .p12 (the non-empty password keeps `security import` happy).
openssl pkcs12 -export -inkey "$TC/key.pem" -in "$TC/cert.pem" \
  -name "Tinycast Self-Signed" -out "$TC/tc.p12" -passout pass:tinycast

# Import into the login keychain, for codesign only.
security import "$TC/tc.p12" -k ~/Library/Keychains/login.keychain-db \
  -P tinycast -T /usr/bin/codesign

rm -rf "$TC"
```

Then let codesign use the key without a prompt on every build. This asks for your login password:

```sh
security set-key-partition-list -S apple-tool:,apple: -s -l "Tinycast Self-Signed" \
  ~/Library/Keychains/login.keychain-db
```

**Never import it with `-A`.** That lets every app on the Mac use the key, and an app signed with it as
`com.xanderthunder.tinycast` inherits Tinycast's Accessibility, Camera and Automation grants.

Verify it's there:

```sh
security find-identity -p codesigning | grep "Tinycast Self-Signed"
```

Now every build (Xcode, VS Code F5, `xcodebuild`, `Scripts/install-local.sh`) signs with it, and you
grant Accessibility once.

## Hardened runtime

Release builds turn on `ENABLE_HARDENED_RUNTIME`; Debug must not, because library validation refuses
Xcode's `Tinycast Dev.debug.dylib` from an identity with no Team ID. Under the hardened runtime a usage
string alone is not enough: `tccd` denies silently unless `Tinycast/Tinycast.entitlements` also holds
the matching entitlement, so a new protected resource needs both.
