# Adapter conformance

Run these checks against the app adapters with a test SSH server, two host keys,
and distinct test credentials. Record credential requests and delivered bytes
at the SSH boundary. Use only disposable credentials and paths.

| Scenario | Required result |
| --- | --- |
| Connect to a trusted endpoint and account | The adapter verifies the trusted server identity before requesting or delivering any stored credential. |
| Change the server key at the same endpoint | AI connect and forward creation or enablement fail before any credential is requested or sent. Updating trust requires a separate app action. |
| Start a forward through a first-use host | No stored credential is released before the user approves the identity in the app. |
| Change hostname, port, or username | The app detaches the old credential or refuses the edit. A subsequent AI connection cannot use the old credential for the new target. |
| Save an edit with identical endpoint values | The original credential remains attached. |
| Rotate a credential during command startup | The redaction values and the credential used by the run come from the same snapshot. Return a typed failure if that snapshot becomes unusable. |
| Execute a command that uses sudo | The credential travels over stdin only. The command line, output sink, logs, and results contain no sudo credential. |
| Emit a snapshot secret split across output chunks | The final result contains the redaction marker and no secret bytes. |
| Stop with work pending | Work settles after cancellation, the adapter releases sessions owned by that run, and unrelated sessions remain open. |
| Revoke during download | The adapter stops at the revision or cancellation boundary and the staged file is discarded. |
