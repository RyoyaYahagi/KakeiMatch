export function canSubmitRegistration(state: {
  editable: boolean;
  busy: boolean;
  registered: boolean;
  categoryConfirmed: boolean;
  accountId: string;
}): boolean {
  if (state.busy || state.registered) return false;
  // Recovery retries an immutable server snapshot, so a closed/empty local account selection must not block it.
  if (!state.editable) return true;
  return state.categoryConfirmed && state.accountId.length > 0;
}

export function isRegistrationSubmitDisabled(state: {
  editable: boolean;
  busy: boolean;
  categoryConfirmed: boolean;
  hasAccounts: boolean;
}): boolean {
  if (state.busy) return true;
  if (!state.editable) return false;
  return !state.categoryConfirmed || !state.hasAccounts;
}
