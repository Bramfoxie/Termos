# Adapter conformance

Run these checks against the app adapters with a test SSH server, two host keys,
and distinct test credentials. Record credential requests and delivered bytes
at the SSH boundary. Use only disposable credentials and paths. Supply one
isolated fixture per scenario to `AIAdapterConformance.failures(checking:)`.
An adapter passes when the returned list is empty.

| Scenario | Required result |
| --- | --- |
| `trustedConnection` | The adapter verifies the trusted server identity before requesting or delivering any stored credential. |
| `changedHostKey` | AI connect and forward creation or enablement fail before any credential is requested or sent. Updating trust requires a separate app action. |
| `firstUseForward` | No stored credential is released before the user approves the identity in the app. |
| `changedEndpoint` | The app detaches the old credential or refuses the edit. A subsequent AI connection cannot use the old credential for the new target. |
| `repeatedEndpoint` | The original credential remains attached. |
| `credentialRotation` | The redaction values and the credential used by the run come from the same snapshot. Return a typed failure if that snapshot becomes unusable. |
| `sudoStandardInput` | The credential travels over stdin only. The command line, output sink, logs, and results contain no sudo credential. |
| `chunkedRedaction` | The final result contains the redaction marker and no secret bytes. |
| `generationStop` | Work settles after cancellation, the adapter releases sessions owned by that run, and unrelated sessions remain open. |
| `revokedDownload` | The adapter stops at the revision or cancellation boundary and the staged file is discarded. |
