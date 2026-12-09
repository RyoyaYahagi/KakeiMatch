import { describe, expect, it } from "vitest";
import { canSubmitRegistration, isRegistrationSubmitDisabled } from "./registration-form-state";

describe("registration-form recovery submit guards", () => {
  it("allows submitting during non-editable recovery even when no open account is selected or available", () => {
    expect(canSubmitRegistration({
      editable: false,
      busy: false,
      registered: false,
      categoryConfirmed: false,
      accountId: "",
    })).toBe(true);

    expect(isRegistrationSubmitDisabled({
      editable: false,
      busy: false,
      categoryConfirmed: false,
      hasAccounts: false,
    })).toBe(false);
  });

  it("still blocks submission while busy or already registered during recovery", () => {
    expect(canSubmitRegistration({
      editable: false,
      busy: true,
      registered: false,
      categoryConfirmed: true,
      accountId: "acc-1",
    })).toBe(false);

    expect(canSubmitRegistration({
      editable: false,
      busy: false,
      registered: true,
      categoryConfirmed: true,
      accountId: "acc-1",
    })).toBe(false);

    expect(isRegistrationSubmitDisabled({
      editable: false,
      busy: true,
      categoryConfirmed: true,
      hasAccounts: true,
    })).toBe(true);
  });

  it("enforces category confirmation and account selection when editable", () => {
    expect(canSubmitRegistration({
      editable: true,
      busy: false,
      registered: false,
      categoryConfirmed: true,
      accountId: "",
    })).toBe(false);

    expect(canSubmitRegistration({
      editable: true,
      busy: false,
      registered: false,
      categoryConfirmed: false,
      accountId: "acc-1",
    })).toBe(false);

    expect(canSubmitRegistration({
      editable: true,
      busy: false,
      registered: false,
      categoryConfirmed: true,
      accountId: "acc-1",
    })).toBe(true);

    expect(isRegistrationSubmitDisabled({
      editable: true,
      busy: false,
      categoryConfirmed: true,
      hasAccounts: false,
    })).toBe(true);

    expect(isRegistrationSubmitDisabled({
      editable: true,
      busy: false,
      categoryConfirmed: false,
      hasAccounts: true,
    })).toBe(true);

    expect(isRegistrationSubmitDisabled({
      editable: true,
      busy: false,
      categoryConfirmed: true,
      hasAccounts: true,
    })).toBe(false);
  });
});
