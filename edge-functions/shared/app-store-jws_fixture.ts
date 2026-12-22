/**
 * Test support: a certificate chain shaped like Apple's and transactions signed
 * with it. Keys are generated on each run; nothing here is a stored secret.
 */

import { Buffer } from "node:buffer";
import { generateKeyPairSync, sign } from "node:crypto";
import type { KeyObject } from "node:crypto";
import { base64url } from "jose";

export const INTERMEDIATE_OID = "1.2.840.113635.100.6.2.1";
export const LEAF_OID = "1.2.840.113635.100.6.11.1";

const day = 24 * 60 * 60 * 1000;
export const daysFromNow = (days: number) => new Date(Date.now() + days * day);

const text = (value: string) => new TextEncoder().encode(value);

function der(tag: number, ...content: (Uint8Array | number[])[]): Uint8Array {
  const body = content.flatMap((c) => [...c]);
  const length = body.length < 0x80
    ? [body.length]
    : body.length < 0x100
    ? [0x81, body.length]
    : [0x82, body.length >> 8, body.length & 0xff];
  return Uint8Array.from([tag, ...length, ...body]);
}
const seq = (...content: Uint8Array[]) => der(0x30, ...content);

function oid(dotted: string): Uint8Array {
  const [first, second, ...rest] = dotted.split(".").map(Number);
  const bytes = [first * 40 + second];
  for (const n of rest) {
    const group = [n & 0x7f];
    for (let left = n >> 7; left > 0; left >>= 7) group.unshift((left & 0x7f) | 0x80);
    bytes.push(...group);
  }
  return der(0x06, bytes);
}

const name = (cn: string) => seq(der(0x31, seq(oid("2.5.4.3"), der(0x0c, text(cn)))));
const time = (date: Date) => der(0x18, text(date.toISOString().replace(/[-:T]|\.\d+/g, "")));
const extension = (id: string, value: Uint8Array, critical = false) =>
  seq(oid(id), ...(critical ? [der(0x01, [0xff])] : []), der(0x04, value));

export interface CertificateSpec {
  subject: string;
  issuer: string;
  curve?: "prime256v1" | "secp384r1";
  isCA?: boolean;
  markers?: string[];
  criticalMarker?: string;
  notBefore?: Date;
  notAfter?: Date;
}

export interface Issued {
  der: Uint8Array;
  key: KeyObject;
}

/** Issues a certificate; self-signed when no issuer key is given. */
export function issue(spec: CertificateSpec, issuerKey?: KeyObject): Issued {
  const keys = generateKeyPairSync("ec", { namedCurve: spec.curve ?? "secp384r1" });
  const algorithm = seq(oid("1.2.840.10045.4.3.3"));
  const extensions = [
    extension("2.5.29.19", spec.isCA ? seq(der(0x01, [0xff])) : seq(), true),
    ...(spec.markers ?? []).map((id) => extension(id, der(0x05))),
    ...(spec.criticalMarker ? [extension(spec.criticalMarker, der(0x05), true)] : []),
  ];
  const tbs = seq(
    der(0xa0, der(0x02, [2])),
    der(0x02, [1]),
    algorithm,
    name(spec.issuer),
    seq(time(spec.notBefore ?? daysFromNow(-365)), time(spec.notAfter ?? daysFromNow(365))),
    name(spec.subject),
    keys.publicKey.export({ format: "der", type: "spki" }) as unknown as Uint8Array,
    der(0xa3, seq(...extensions)),
  );
  const signature = sign("sha384", tbs, issuerKey ?? keys.privateKey) as unknown as Uint8Array;
  return { der: new Uint8Array(seq(tbs, algorithm, der(0x03, [0], signature))), key: keys.privateKey };
}

export interface Chain {
  root: Issued;
  intermediate: Issued;
  leaf: Issued;
}

export function makeChain(
  overrides: { leaf?: Partial<CertificateSpec>; intermediate?: Partial<CertificateSpec> } = {},
): Chain {
  const root = issue({ subject: "Root", issuer: "Root", isCA: true });
  const intermediate = issue({
    subject: "Intermediate",
    issuer: "Root",
    isCA: true,
    markers: [INTERMEDIATE_OID],
    ...overrides.intermediate,
  }, root.key);
  const leaf = issue({
    subject: "Leaf",
    issuer: "Intermediate",
    curve: "prime256v1",
    markers: [LEAF_OID],
    ...overrides.leaf,
  }, intermediate.key);
  return { root, intermediate, leaf };
}

const encodeJson = (value: unknown) => base64url.encode(JSON.stringify(value));
export const x5cOf = (chain: Chain) =>
  [chain.leaf, chain.intermediate, chain.root].map((c) => Buffer.from(c.der).toString("base64"));

export function signTransaction(
  chain: Chain,
  payload: Record<string, unknown> = {},
  header: Record<string, unknown> = {},
): Promise<string> {
  return signJws(chain, {
    transactionId: "2000",
    originalTransactionId: "1000",
    bundleId: "com.wellvo.ios",
    productId: "net.wellvo.family.monthly",
    environment: "Production",
    purchaseDate: daysFromNow(-1).getTime(),
    expiresDate: daysFromNow(29).getTime(),
    ...payload,
  }, header);
}

/** `data` holds the inner JWS strings, as Apple sends them. */
export function signNotification(
  chain: Chain,
  notificationType: string,
  data: Record<string, unknown> = {},
  payload: Record<string, unknown> = {},
): Promise<string> {
  return signJws(chain, {
    notificationType,
    notificationUUID: "cccccccc-0000-4000-8000-000000000003",
    version: "2.0",
    data: { bundleId: "com.wellvo.ios", environment: "Production", ...data },
    ...payload,
  });
}

export async function signJws(
  chain: Chain,
  payload: Record<string, unknown>,
  header: Record<string, unknown> = {},
): Promise<string> {
  const input = `${encodeJson({ alg: "ES256", x5c: x5cOf(chain), ...header })}.${
    encodeJson({ signedDate: Date.now(), ...payload })
  }`;
  const key = await crypto.subtle.importKey(
    "pkcs8",
    new Uint8Array(chain.leaf.key.export({ format: "der", type: "pkcs8" }) as unknown as Uint8Array),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    new TextEncoder().encode(input),
  );
  return `${input}.${base64url.encode(new Uint8Array(signature))}`;
}
