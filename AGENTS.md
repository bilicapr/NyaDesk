# Repository delivery rules

For each completed Android product change, deliver a versioned build, not just a source diff:

1. Increment both `versionName` and `versionCode` in `app/build.gradle.kts` once for the change set, before packaging. Do not reuse the previous version or rename an old APK.
2. Run `scripts/package-debug.ps1` to test, build, and write the versioned APK and SHA-256 file to `dist/`. Ensure native transport libraries have been built first.
3. Verify the manifest version in the actual APK. Review `git status` and the diff; commit the intended source and documentation, then push the current tracked branch to GitHub. Do not force-push, commit secrets or ignored build outputs, or claim delivery if the push failed.
4. Report the APK path, test result, commit and push status. If credentials or remote conflicts block delivery, report the blocker rather than rewriting remote history.

Keep screen composables separate from device/history policies, persistence and transport implementations. Route session changes through `ui/navigation`; preserve all four supported locales. Appearance defaults to system and explicit light/dark choices must persist locally.
