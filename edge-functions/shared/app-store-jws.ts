/**
 * Verifies what Apple signs with JWS, a StoreKit 2 transaction or an App Store
 * server notification, offline: the certificate chain in the header up to a
 * pinned Apple root, then the ES256 signature over the payload.
 *
 * https://developer.apple.com/documentation/appstoreserverapi/jwstransactiondecodedpayload
 * https://developer.apple.com/documentation/appstoreservernotifications/responsebodyv2decodedpayload
 *
 * Validity dates are checked at the payload's signedDate, as Apple's own server
 * library does offline. A yearly subscriber's device can hold a transaction
 * signed by a certificate that has since expired, and that purchase is still good.
 * Certificate revocation (OCSP) is not checked: it would make every purchase
 * depend on a network call to Apple.
 */

import { Buffer } from "node:buffer";
import { verify as verifySignature } from "node:crypto";
import { base64url } from "jose";

/**
 * Apple Root CA - G3 (public certificate), from
 * https://www.apple.com/certificateauthority/AppleRootCA-G3.cer
 * SHA-256 as Apple publishes it in https://support.apple.com/en-us/126047:
 */
export const APPLE_ROOT_CA_G3_SHA256 = "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179";
export const APPLE_ROOT_CA_G3 = decodeBase64(
  "MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwSQXBwbGUgUm9vdCBDQSAtIEczMSYwJAYD" +
  "VQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcN" +
  "MTQwNDMwMTgxOTA2WhcNMzkwNDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBSb290IENBIC0gRzMxJjAkBgNVBAsMHUFw" +
  "cGxlIENlcnRpZmljYXRpb24gQXV0aG9yaXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzB2MBAGByqGSM49" +
  "AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHcFBbZDuWmBSp3ZHtfTjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA" +
  "/VhYDKX1DyxNB0cTddqXl5dvMVztK517IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySr" +
  "MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gAMGUCMQCD6cHEFl4aXTQY2e3v9GwOAEZL" +
  "uN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4at+qIxUCMG1mihDK1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM" +
  "6BgD56KyKA==",
);

// Extensions Apple puts in the certificates that sign App Store data. Other
// certificates issued under the same root do not carry them.
const OID_APPLE_INTERMEDIATE = "1.2.840.113635.100.6.2.1";
const OID_APPLE_RECEIPT_SIGNING = "1.2.840.113635.100.6.11.1";

const OID_BASIC_CONSTRAINTS = "2.5.29.19";
const OID_KEY_USAGE = "2.5.29.15";
const OID_EC_PUBLIC_KEY = "1.2.840.10045.2.1";
const OID_P256 = "1.2.840.10045.3.1.7";
const SIGNATURE_HASHES: Record<string, string> = {
  "1.2.840.10045.4.3.2": "sha256",
  "1.2.840.10045.4.3.3": "sha384",
};

const CLOCK_SKEW_MS = 5 * 60 * 1000;

export type JwsFailure =
  | "malformed"
  | "untrusted_chain"
  | "certificate_not_valid_at_signing"
  | "not_an_app_store_certificate"
  | "bad_signature"
  | "wrong_bundle_id";

export class AppStoreJwsError extends Error {
  constructor(readonly reason: JwsFailure, detail: string) {
    super(`${reason}: ${detail}`);
    this.name = "AppStoreJwsError";
  }
}

export interface AppStoreTransaction {
  transactionId: string;
  originalTransactionId: string;
  bundleId: string;
  productId: string;
  environment: "Production" | "Sandbox";
  /** Lower-cased. Absent when the purchase was not started by a signed-in user in the app. */
  appAccountToken?: string;
  purchaseDate: Date;
  signedDate: Date;
  /** End of the period bought, whether or not it was refunded. */
  expiresDate?: Date;
  /** When access ends: the refund date if Apple took the purchase back, else the expiry. */
  endsAt?: Date;
}

export interface VerifyOptions {
  bundleId: string;
  /** Trusted root, DER. Only tests pass one. */
  root?: Uint8Array;
  now?: Date;
}

/** The parts of a server notification this server uses. */
export interface AppStoreNotification {
  notificationUUID: string;
  notificationType: string;
  subtype?: string;
  environment?: string;
  signedDate: Date;
  /** Absent on notifications about no single purchase, such as TEST. */
  transaction?: AppStoreTransaction;
  /** End of Apple's billing grace period, while a failed renewal is retried. */
  gracePeriodExpiresDate?: Date;
}

/** Throws AppStoreJwsError unless every check passes. */
export async function verifyAppStoreTransaction(
  jws: string,
  options: VerifyOptions,
): Promise<AppStoreTransaction> {
  const { payload, signedDate } = await verifyJws(jws, options);
  const expiresDate = optionalDate(payload, "expiresDate");
  const transaction: AppStoreTransaction = {
    transactionId: requireString(payload, "transactionId"),
    originalTransactionId: requireString(payload, "originalTransactionId"),
    bundleId: requireString(payload, "bundleId"),
    productId: requireString(payload, "productId"),
    environment: requireEnvironment(payload),
    appAccountToken: payload.appAccountToken == null
      ? undefined
      : requireString(payload, "appAccountToken").toLowerCase(),
    purchaseDate: requireDate(payload, "purchaseDate"),
    signedDate,
    expiresDate,
    endsAt: optionalDate(payload, "revocationDate") ?? expiresDate,
  };
  requireBundle(transaction.bundleId, options);
  return transaction;
}

/**
 * Throws AppStoreJwsError unless every check passes, for the notification and for
 * the signed transaction and renewal info inside it.
 */
export async function verifyAppStoreNotification(
  jws: string,
  options: VerifyOptions,
): Promise<AppStoreNotification> {
  const { payload, signedDate } = await verifyJws(jws, options);
  // Which of these is present depends on the type; each names the app.
  const about = [payload.data, payload.summary, payload.externalPurchaseToken, payload.appData].find((v) =>
    typeof v === "object" && v !== null
  ) as Record<string, unknown> | undefined;
  if (!about) throw new AppStoreJwsError("malformed", "notification names no app");
  requireBundle(requireString(about, "bundleId"), options);

  const { signedTransactionInfo, signedRenewalInfo } = about;
  const renewal = signedRenewalInfo == null
    ? undefined
    : await verifyJws(requireString(about, "signedRenewalInfo"), options);
  return {
    notificationUUID: requireString(payload, "notificationUUID"),
    notificationType: requireString(payload, "notificationType"),
    subtype: payload.subtype == null ? undefined : requireString(payload, "subtype"),
    environment: about.environment == null ? undefined : requireString(about, "environment"),
    signedDate,
    transaction: signedTransactionInfo == null
      ? undefined
      : await verifyAppStoreTransaction(requireString(about, "signedTransactionInfo"), options),
    gracePeriodExpiresDate: renewal && optionalDate(renewal.payload, "gracePeriodExpiresDate"),
  };
}

/** The payload, once the chain and the signature over it have been checked. */
async function verifyJws(
  jws: string,
  { root = APPLE_ROOT_CA_G3, now = new Date() }: VerifyOptions,
): Promise<{ payload: Record<string, unknown>; signedDate: Date }> {
  const parts = jws.split(".");
  if (parts.length !== 3) throw new AppStoreJwsError("malformed", "not a compact JWS");
  const header = decodeJson(parts[0]);
  const payload = decodeJson(parts[1]);
  if (header.alg !== "ES256") throw new AppStoreJwsError("malformed", "alg is not ES256");
  if (header.crit !== undefined) throw new AppStoreJwsError("malformed", "unsupported crit header");

  const signedDate = requireDate(payload, "signedDate");
  if (signedDate.getTime() > now.getTime() + CLOCK_SKEW_MS) {
    throw new AppStoreJwsError("malformed", "signedDate is in the future");
  }

  const leafKey = verifyAppleChain(header.x5c, signedDate, root);
  const key = await crypto.subtle.importKey(
    "spki",
    // Copied so the type is ArrayBuffer-backed, which WebCrypto requires.
    new Uint8Array(leafKey),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["verify"],
  );
  const signed = await crypto.subtle.verify(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    new Uint8Array(decodePart(parts[2])),
    new TextEncoder().encode(`${parts[0]}.${parts[1]}`),
  );
  if (!signed) throw new AppStoreJwsError("bad_signature", "payload signature does not match");

  return { payload, signedDate };
}

/**
 * Checks an x5c header (leaf, intermediate, root) at a point in time and returns
 * the leaf's public key as SPKI.
 */
export function verifyAppleChain(x5c: unknown, at: Date, rootDer: Uint8Array): Uint8Array {
  if (!Array.isArray(x5c) || x5c.length !== 3 || !x5c.every((c) => typeof c === "string")) {
    throw new AppStoreJwsError("malformed", "x5c must hold three certificates");
  }
  const [leaf, intermediate, sentRoot] = (x5c as string[]).map((c) => parseCertificate(decodeBase64(c)));
  const root = parseCertificate(rootDer);
  if (!equal(sentRoot.der, root.der)) {
    throw new AppStoreJwsError("untrusted_chain", "chain does not end at the pinned root");
  }

  for (const [certificate, issuer] of [[intermediate, root], [leaf, intermediate]]) {
    if (!issuer.isCA || !equal(certificate.issuer, issuer.subject) || !isSignedBy(certificate, issuer)) {
      throw new AppStoreJwsError("untrusted_chain", "certificate was not issued by the next one");
    }
  }
  for (const { notBefore, notAfter } of [leaf, intermediate, root]) {
    if (at < notBefore || at > notAfter) {
      throw new AppStoreJwsError("certificate_not_valid_at_signing", "signed outside the validity dates");
    }
  }
  if (
    leaf.isCA || !leaf.extensions.has(OID_APPLE_RECEIPT_SIGNING) ||
    !intermediate.extensions.has(OID_APPLE_INTERMEDIATE)
  ) {
    throw new AppStoreJwsError("not_an_app_store_certificate", "Apple marker extension missing");
  }
  if (leaf.curve !== OID_P256) throw new AppStoreJwsError("malformed", "leaf key is not P-256");
  return leaf.spki;
}

function isSignedBy(certificate: Certificate, issuer: Certificate): boolean {
  try {
    return verifySignature(
      certificate.signatureHash,
      Buffer.from(certificate.tbs),
      { key: Buffer.from(issuer.spki), format: "der", type: "spki" },
      Buffer.from(certificate.signature),
    );
  } catch {
    return false; // a signature that does not even parse
  }
}

// ---------------------------------------------------------------------------
// X.509. Deno 2.1's node:crypto X509Certificate exposes neither extensions nor
// verify(), so this reads the few DER fields the checks above need. Anything
// unexpected throws, which rejects the transaction.
// ---------------------------------------------------------------------------

interface Certificate {
  der: Uint8Array;
  tbs: Uint8Array;
  issuer: Uint8Array;
  subject: Uint8Array;
  notBefore: Date;
  notAfter: Date;
  spki: Uint8Array;
  curve: string;
  extensions: Map<string, Uint8Array>;
  isCA: boolean;
  signatureHash: string;
  signature: Uint8Array;
}

interface Tlv {
  tag: number;
  value: Uint8Array;
  /** Tag, length and value together. */
  raw: Uint8Array;
}

const TAG = {
  boolean: 0x01, integer: 0x02, bitString: 0x03, octetString: 0x04, oid: 0x06,
  utcTime: 0x17, generalizedTime: 0x18, sequence: 0x30, version: 0xa0, extensions: 0xa3,
};

function parseCertificate(der: Uint8Array): Certificate {
  const outer = readAll(der);
  if (outer.length !== 1) throw badCertificate("trailing data");
  const [tbs, algorithm, signature, ...rest] = readAll(expect(outer[0], TAG.sequence));
  if (rest.length) throw badCertificate("unexpected fields");

  const [version, serial, innerAlgorithm, issuer, validity, subject, spki, ...optional] = readAll(
    expect(tbs, TAG.sequence),
  );
  const [versionNumber] = readAll(expect(version, TAG.version));
  if (expect(versionNumber, TAG.integer).join() !== "2") throw badCertificate("not version 3");
  expect(serial, TAG.integer);

  // The signed copy of the algorithm must be the one actually used.
  if (!equal(expect(algorithm, TAG.sequence), expect(innerAlgorithm, TAG.sequence))) {
    throw badCertificate("signature algorithm mismatch");
  }
  const signatureHash = SIGNATURE_HASHES[readOid(readAll(algorithm.value)[0])];
  if (!signatureHash) throw badCertificate("unsupported signature algorithm");

  const [notBefore, notAfter] = readAll(expect(validity, TAG.sequence)).map(readTime);
  const [keyAlgorithm] = readAll(expect(spki, TAG.sequence));
  const [keyType, curve] = readAll(expect(keyAlgorithm, TAG.sequence)).map(readOid);
  if (keyType !== OID_EC_PUBLIC_KEY) throw badCertificate("not an EC key");

  const extensions = readExtensions(optional.find((field) => field.tag === TAG.extensions));
  return {
    der,
    tbs: tbs.raw,
    issuer: expect(issuer, TAG.sequence),
    subject: expect(subject, TAG.sequence),
    notBefore,
    notAfter,
    spki: spki.raw,
    curve,
    extensions,
    isCA: readIsCA(extensions.get(OID_BASIC_CONSTRAINTS)),
    signatureHash,
    signature: readBitString(signature),
  };
}

function readExtensions(field: Tlv | undefined): Map<string, Uint8Array> {
  const extensions = new Map<string, Uint8Array>();
  if (!field) return extensions;
  const [list] = readAll(field.value);
  for (const extension of readAll(expect(list, TAG.sequence))) {
    const [id, ...rest] = readAll(expect(extension, TAG.sequence));
    const oid = readOid(id);
    const critical = rest.length === 2 && expect(rest[0], TAG.boolean)[0] !== 0;
    if (critical && oid !== OID_BASIC_CONSTRAINTS && oid !== OID_KEY_USAGE) {
      throw badCertificate(`unknown critical extension ${oid}`);
    }
    if (extensions.has(oid)) throw badCertificate(`duplicate extension ${oid}`);
    extensions.set(oid, expect(rest[rest.length - 1], TAG.octetString));
  }
  return extensions;
}

function readIsCA(basicConstraints: Uint8Array | undefined): boolean {
  if (!basicConstraints) return false;
  const [flag] = readAll(expect(readAll(basicConstraints)[0], TAG.sequence));
  return flag?.tag === TAG.boolean && flag.value[0] !== 0;
}

function readAll(data: Uint8Array): Tlv[] {
  const items: Tlv[] = [];
  let at = 0;
  while (at < data.length) {
    const start = at;
    const tag = data[at++];
    let length = data[at++];
    if (length === undefined || length === 0x80 || length > 0x84) throw badCertificate("bad length");
    if (length > 0x80) {
      let bytes = length & 0x7f;
      length = 0;
      while (bytes-- > 0) length = length * 256 + (data[at++] ?? NaN);
    }
    const end = at + length;
    if (!(end <= data.length)) throw badCertificate("truncated");
    items.push({ tag, value: data.subarray(at, end), raw: data.subarray(start, end) });
    at = end;
  }
  return items;
}

function expect(item: Tlv | undefined, tag: number): Uint8Array {
  if (item?.tag !== tag) throw badCertificate(`expected tag ${tag}`);
  return item.value;
}

function readBitString(item: Tlv): Uint8Array {
  const value = expect(item, TAG.bitString);
  if (value[0] !== 0) throw badCertificate("unexpected unused bits");
  return value.subarray(1);
}

function readOid(item: Tlv): string {
  const numbers: number[] = [];
  let current = 0;
  for (const byte of expect(item, TAG.oid)) {
    current = current * 128 + (byte & 0x7f);
    if (byte & 0x80) continue;
    numbers.push(current);
    current = 0;
  }
  const first = Math.min(Math.floor(numbers[0] / 40), 2);
  return [first, numbers[0] - first * 40, ...numbers.slice(1)].join(".");
}

function readTime(item: Tlv): Date {
  let text = new TextDecoder().decode(item.value);
  // UTCTime has a two-digit year; RFC 5280 splits the centuries at 50.
  if (item.tag === TAG.utcTime) text = (Number(text.slice(0, 2)) < 50 ? "20" : "19") + text;
  else if (item.tag !== TAG.generalizedTime) throw badCertificate("bad time");
  const match = /^(\d{4})(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)Z$/.exec(text);
  if (!match) throw badCertificate("bad time");
  const [, year, month, day, hour, minute, second] = match;
  const date = new Date(`${year}-${month}-${day}T${hour}:${minute}:${second}Z`);
  if (Number.isNaN(date.getTime())) throw badCertificate("bad time");
  return date;
}

function badCertificate(detail: string): AppStoreJwsError {
  return new AppStoreJwsError("malformed", `certificate: ${detail}`);
}

// ---------------------------------------------------------------------------
// Decoding
// ---------------------------------------------------------------------------

function decodeBase64(text: string): Uint8Array {
  try {
    return Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
  } catch {
    throw badCertificate("bad base64");
  }
}

function decodePart(part: string): Uint8Array {
  try {
    return base64url.decode(part);
  } catch {
    throw new AppStoreJwsError("malformed", "bad base64url");
  }
}

function decodeJson(part: string): Record<string, unknown> {
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder().decode(decodePart(part)));
  } catch {
    throw new AppStoreJwsError("malformed", "bad JSON");
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new AppStoreJwsError("malformed", "not a JSON object");
  }
  return value as Record<string, unknown>;
}

function requireString(payload: Record<string, unknown>, field: string): string {
  const value = payload[field];
  if (typeof value !== "string" || value === "") throw new AppStoreJwsError("malformed", `missing ${field}`);
  return value;
}

function requireDate(payload: Record<string, unknown>, field: string): Date {
  const value = payload[field];
  const date = new Date(typeof value === "number" ? value : NaN);
  if (Number.isNaN(date.getTime())) throw new AppStoreJwsError("malformed", `missing ${field}`);
  return date;
}

function optionalDate(payload: Record<string, unknown>, field: string): Date | undefined {
  return payload[field] == null ? undefined : requireDate(payload, field);
}

function requireBundle(actual: string, { bundleId }: VerifyOptions): void {
  if (actual !== bundleId) throw new AppStoreJwsError("wrong_bundle_id", "signed for another app");
}

function requireEnvironment(payload: Record<string, unknown>): "Production" | "Sandbox" {
  const value = payload.environment;
  if (value !== "Production" && value !== "Sandbox") {
    throw new AppStoreJwsError("malformed", "unknown environment");
  }
  return value;
}

function equal(a: Uint8Array, b: Uint8Array): boolean {
  return a.length === b.length && a.every((byte, i) => byte === b[i]);
}
