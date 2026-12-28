# Password reset

"Forgot your password?" on the sign-in screen emails a link. The link opens Lumen, signs the person in and asks for a new password.

Before it works, once, in the Supabase dashboard:

1. Authentication, URL Configuration, Redirect URLs: add `lumen://auth/new-password`. Without it the link opens the site URL instead of Lumen.
2. Authentication, Emails: check that the "Reset password" template uses `{{ .ConfirmationURL }}` (the default does).
3. Before a public release, set up your own SMTP server. Supabase's built-in one sends only a few emails an hour.

The link works only on the phone that asked for it, and only for as long as the project's email link expiry allows.
