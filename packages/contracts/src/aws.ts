import * as Schema from "effect/Schema";

import { TrimmedNonEmptyString } from "./baseSchemas.ts";

/**
 * An MC's AWS connections (`HalC2.Aws`), Settings → Integrations → AWS: the ways the MC
 * signs in to AWS for the `aws.billing` flow node. Access keys stay in the MC's secret
 * store: no payload carries them, and `keysSet` is all a client learns.
 */
export const AwsConnectionType = Schema.Literals([
  /** A profile in the MC's AWS config; an SSO profile signs in with a device code. */
  "profile",
  /** An access key kept in the MC's secret store. */
  "keys",
  /** A role taken on with another connection (`source`). */
  "assumeRole",
  /** The MC's own credentials: its environment, instance role or default profile. */
  "default",
]);
export type AwsConnectionType = typeof AwsConnectionType.Type;

/** A connection's id: lowercase letters, digits and dashes. */
export const AwsConnectionId = TrimmedNonEmptyString.check(
  Schema.isPattern(/^[a-z0-9][a-z0-9-]{0,62}$/),
);

/** How a connection signs in, as `integrations.aws.save` takes it. */
export const AwsConnectionInput = Schema.Struct({
  /** Left out, the MC makes one from the name. */
  id: Schema.optional(AwsConnectionId),
  name: TrimmedNonEmptyString,
  type: AwsConnectionType,
  profile: Schema.optional(Schema.String),
  region: Schema.optional(Schema.String),
  roleArn: Schema.optional(Schema.String),
  externalId: Schema.optional(Schema.String),
  /** The connection an assumed role is taken on with. */
  source: Schema.optional(Schema.String),
});
export type AwsConnectionInput = typeof AwsConnectionInput.Type;

export const AwsConnection = Schema.Struct({
  id: AwsConnectionId,
  name: Schema.String,
  type: AwsConnectionType,
  profile: Schema.NullOr(Schema.String),
  region: Schema.NullOr(Schema.String),
  roleArn: Schema.NullOr(Schema.String),
  externalId: Schema.NullOr(Schema.String),
  source: Schema.NullOr(Schema.String),
  keysSet: Schema.Boolean,
  /** Who it last signed in as (`sts get-caller-identity`), and when. */
  accountId: Schema.NullOr(Schema.String),
  arn: Schema.NullOr(Schema.String),
  verifiedAt: Schema.NullOr(Schema.String),
  /** Why it last could not sign in, explained. */
  error: Schema.NullOr(Schema.String),
});
export type AwsConnection = typeof AwsConnection.Type;

/** A profile in the MC's AWS config, to pick from. */
export const AwsProfile = Schema.Struct({
  name: Schema.String,
  /** Signs in through IAM Identity Center, with a device code. */
  sso: Schema.Boolean,
  region: Schema.NullOr(Schema.String),
  accountId: Schema.NullOr(Schema.String),
  role: Schema.NullOr(Schema.String),
  sourceProfile: Schema.NullOr(Schema.String),
  /** It has a key in the AWS credentials file (never sent). */
  keys: Schema.Boolean,
});
export type AwsProfile = typeof AwsProfile.Type;

/**
 * An SSO device-code sign-in under way: `waiting` carries where to confirm `code`. It goes
 * when the sign-in ends, or stays `failed` with the reason.
 */
export const AwsSignIn = Schema.Struct({
  connection: Schema.String,
  profile: Schema.String,
  status: Schema.Literals(["starting", "waiting", "failed"]),
  url: Schema.NullOr(Schema.String),
  code: Schema.NullOr(Schema.String),
  error: Schema.NullOr(Schema.String),
});
export type AwsSignIn = typeof AwsSignIn.Type;

export const AwsStatus = Schema.Struct({
  connections: Schema.Array(AwsConnection),
  profiles: Schema.Array(AwsProfile),
  signIn: Schema.NullOr(AwsSignIn),
});
export type AwsStatus = typeof AwsStatus.Type;

/**
 * The MC's AWS methods, over the protocol 3 `rpc` frame, outside `WS_METHODS` like Slack's.
 * `save` adds a connection or changes the one with its id and answers `{id, status}`; the
 * rest answer the status, except `verify` (`AwsIdentity`) and `signIn` (`AwsSignIn`).
 */
export const AWS_METHODS = {
  status: "integrations.aws.status",
  save: "integrations.aws.save",
  remove: "integrations.aws.remove",
  saveKeys: "integrations.aws.saveKeys",
  forgetKeys: "integrations.aws.forgetKeys",
  verify: "integrations.aws.verify",
  signIn: "integrations.aws.signIn",
} as const;

export const AwsSaveInput = Schema.Struct({ connection: AwsConnectionInput });
export const AwsSaveResult = Schema.Struct({ id: AwsConnectionId, status: AwsStatus });

export const AwsConnectionRef = Schema.Struct({ id: AwsConnectionId });

export const AwsSaveKeysInput = Schema.Struct({
  id: AwsConnectionId,
  accessKeyId: TrimmedNonEmptyString,
  secretAccessKey: TrimmedNonEmptyString,
  sessionToken: Schema.optional(Schema.String),
});

/** Who a connection signs in as. */
export const AwsIdentity = Schema.Struct({ accountId: Schema.String, arn: Schema.String });
export type AwsIdentity = typeof AwsIdentity.Type;

/**
 * `{type: "aws", mc}` pushes `{t: "aws", status}` at once and on every change. It is about
 * one MC's host, so it is named by MC.
 */
export const AwsShape = Schema.Struct({
  type: Schema.Literal("aws"),
  mc: TrimmedNonEmptyString,
});
