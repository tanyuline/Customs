# Customs

Import/export escrow for international cargo on the Stacks blockchain. The contract enforces a structured shipment lifecycle: bill-of-lading verification, duty payment holds, port-authority inspection, and escrow settlement. All funds are held on-chain and released only when the required compliance steps are satisfied or a dispute is resolved.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Shipment Lifecycle](#shipment-lifecycle)
- [Status Codes](#status-codes)
- [Contract Functions](#contract-functions)
  - [Admin Functions](#admin-functions)
  - [Shipment Lifecycle Functions](#shipment-lifecycle-functions)
  - [Dispute Management](#dispute-management)
  - [Cancellation and Timeout](#cancellation-and-timeout)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Data Structures](#data-structures)
- [Installation](#installation)
- [Testing](#testing)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

`Customs.clar` is a Clarity smart contract that models the financial and compliance workflow of international cargo shipments. An exporter creates a shipment record, the importer funds an escrow account with the declared duty amount, and a chain of on-chain approvals — bill-of-lading verification, duty payment confirmation, cargo inspection — culminates in a port-authority-triggered release that settles the escrow. Disputes at any stage are resolved by a registered port authority, whose ruling determines how the escrowed STX is distributed.

The platform charges a configurable basis-point fee on each escrow deposit, which accumulates in the contract and is withdrawable by the contract owner.

---

## Features

- **Bill-of-lading verification** — SHA-256 hash of the BOL document is committed at shipment creation and verified on-chain by a registered authority before the shipment can advance.
- **Duty payment hold** — the importer deposits the required duty amount plus a platform fee into the contract escrow before the BOL is verified, ensuring funds are available before any goods are released.
- **Multi-role access control** — distinct principal roles for contract owner, port authorities, and customs inspectors, each with scoped permissions.
- **Structured inspection reporting** — inspectors submit pass/fail findings and a contraband flag; the outcome drives automatic escrow routing.
- **Port-release triggers** — a port authority calls a single function to settle the escrow: funds go to the exporter on a clean pass, back to the importer on a failed inspection, or to the contract owner as a seizure on a contraband flag.
- **Dispute management** — either party can raise a dispute during any active pre-settlement state; a port authority issues a ruling of `release`, `refund`, or `split`.
- **Deadline enforcement** — every shipment carries a block-height deadline; once expired, the importer can reclaim the escrowed duty without waiting for further approvals.
- **Configurable platform fee** — fee is expressed in basis points (max 500 bps / 5 %) and can be updated by the contract owner at any time.
- **Transparent read-only queries** — callers can inspect every record (shipment, BOL verification, duty payment, inspection report, dispute) and request a human-readable status label or an escrow deposit quote without sending a transaction.

---

## Shipment Lifecycle

```
Exporter                  Importer              Port Authority / Inspector
    |                         |                          |
    |-- create-shipment ------>|                          |
    |                         |-- fund-escrow ---------->|
    |                         |                          |-- verify-bol
    |                         |-- confirm-duty-payment ->|
    |                         |                          |-- submit-inspection-report
    |                         |                          |-- trigger-port-release
    |                         |                          |
    |          [on pass]      |<-- escrow -> exporter    |
    |          [on fail]      |<-- escrow -> importer    |
    |          [contraband]   |<-- escrow -> owner       |
```

A dispute can be raised by either party at any active pre-settlement state, freezing the workflow until a port authority issues a ruling.

---

## Status Codes

| Code | Constant | Description |
|------|----------|-------------|
| 0 | `STATUS-PENDING` | Shipment created; awaiting escrow funding |
| 1 | `STATUS-BOL-VERIFIED` | Bill of lading confirmed on-chain |
| 2 | `STATUS-DUTY-HELD` | Escrow funded; duty hold active |
| 3 | `STATUS-DUTY-PAID` | Duty payment reference recorded |
| 4 | `STATUS-INSPECTED` | Cargo inspected at port |
| 5 | `STATUS-RELEASED` | Port release triggered; escrow settled |
| 6 | `STATUS-DISPUTED` | Under active dispute |
| 7 | `STATUS-CANCELLED` | Cancelled or refunded |
| 8 | `STATUS-REJECTED` | Rejected at port (failed inspection or contraband) |

---

## Contract Functions

### Admin Functions

---

#### `register-port-authority`

Registers a principal as an approved port authority.

| Parameter | Type | Description |
|-----------|------|-------------|
| `who` | `principal` | Stacks address to register |
| `name` | `string-ascii 64` | Human-readable authority name |

- Caller: contract owner only.
- The registered principal gains the ability to verify BOLs, confirm duty payments, submit inspection reports, trigger port releases, and resolve disputes.
- Returns `(ok true)` on success.

---

#### `deactivate-port-authority`

Removes active status from a registered port authority without deleting the record.

| Parameter | Type | Description |
|-----------|------|-------------|
| `who` | `principal` | Address of the authority to deactivate |

- Caller: contract owner only.
- Returns `(ok true)` on success.

---

#### `register-inspector`

Registers a principal as an approved customs inspector associated with a specific port code.

| Parameter | Type | Description |
|-----------|------|-------------|
| `who` | `principal` | Stacks address to register |
| `name` | `string-ascii 64` | Human-readable inspector name |
| `port` | `string-ascii 32` | Port code the inspector operates at |

- Caller: contract owner only.
- Inspectors may verify BOLs and submit inspection reports.
- Returns `(ok true)` on success.

---

#### `deactivate-inspector`

Removes active status from a registered inspector.

| Parameter | Type | Description |
|-----------|------|-------------|
| `who` | `principal` | Address of the inspector to deactivate |

- Caller: contract owner only.
- Returns `(ok true)` on success.

---

#### `set-platform-fee`

Updates the platform fee charged on each escrow deposit.

| Parameter | Type | Description |
|-----------|------|-------------|
| `bps` | `uint` | Fee in basis points (1 bps = 0.01 %; maximum 500 = 5 %) |

- Caller: contract owner only.
- Fee applies to subsequent `fund-escrow` calls; existing funded shipments are unaffected.
- Returns `(ok true)` on success.

---

#### `withdraw-platform-fees`

Transfers all accumulated platform fees to a specified recipient.

| Parameter | Type | Description |
|-----------|------|-------------|
| `recipient` | `principal` | Destination address for the fee balance |

- Caller: contract owner only.
- Resets the internal fee balance to zero.
- Returns an STX transfer response on success.

---

### Shipment Lifecycle Functions

---

#### `create-shipment`

Creates a new shipment record. The exporter commits all cargo metadata and the expected duty amount. No funds are transferred at this step.

| Parameter | Type | Description |
|-----------|------|-------------|
| `importer` | `principal` | Counterparty who will fund the escrow |
| `bol-hash` | `buff 32` | SHA-256 hash of the bill-of-lading document |
| `cargo-desc` | `string-ascii 128` | Human-readable description of the cargo |
| `origin-port` | `string-ascii 32` | Departure port code |
| `destination-port` | `string-ascii 32` | Arrival port code |
| `hs-code` | `string-ascii 16` | Harmonized System commodity classification code |
| `cargo-value-ustx` | `uint` | Declared cargo value in micro-STX |
| `duty-amount-ustx` | `uint` | Duty amount to be held in escrow (micro-STX) |
| `deadline-blocks` | `uint` | Number of blocks from now before the shipment expires |

- Caller: any principal (acts as exporter); must differ from `importer`.
- All string and numeric parameters must be non-zero/non-empty.
- Returns `(ok <shipment-id>)` — the auto-incremented identifier for the new shipment.

---

#### `fund-escrow`

The importer deposits the duty amount plus the platform fee into the contract escrow, advancing the shipment to `STATUS-DUTY-HELD`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment to fund |

- Caller: the importer recorded on the shipment.
- Shipment must be in `STATUS-PENDING` and not expired.
- The transfer amount equals `duty-amount-ustx + platform-fee`. Call `quote-escrow-deposit` beforehand to calculate the exact total.
- Returns `(ok <total-ustx-transferred>)` on success.

---

#### `verify-bol`

A registered port authority or inspector confirms that the submitted BOL hash matches the hash committed by the exporter, advancing the shipment to `STATUS-BOL-VERIFIED`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |
| `submitted-bol-hash` | `buff 32` | SHA-256 hash of the physical BOL document being verified |
| `remarks` | `string-ascii 256` | Verification notes or comments |

- Caller: a registered and active port authority or inspector.
- Shipment must be in `STATUS-DUTY-HELD` and not expired.
- The submitted hash must be byte-for-byte identical to the `bol-hash` stored at creation; a mismatch returns `ERR-BOL-MISMATCH`.
- Records the verifier in `bol-verifications`.
- Returns `(ok true)` on success.

---

#### `confirm-duty-payment`

Records the off-chain duty payment receipt reference, advancing the shipment to `STATUS-DUTY-PAID`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |
| `receipt-ref` | `string-ascii 64` | External duty payment receipt identifier |

- Caller: the importer or a registered port authority.
- Shipment must be in `STATUS-BOL-VERIFIED` and not expired.
- Records payment details in `duty-payments`.
- Returns `(ok true)` on success.

---

#### `submit-inspection-report`

A registered inspector records the results of the physical cargo inspection at the port, advancing the shipment to `STATUS-INSPECTED`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |
| `passed` | `bool` | Whether the inspection passed |
| `findings` | `string-ascii 512` | Detailed inspection findings |
| `contraband-flag` | `bool` | Whether contraband was detected |

- Caller: a registered and active customs inspector.
- Shipment must be in `STATUS-DUTY-PAID` and not expired.
- When `contraband-flag` is `true`, the subsequent `trigger-port-release` will transfer the escrow to the contract owner as a seizure regardless of `passed`.
- Records the full report in `inspection-reports`.
- Returns `(ok true)` on success.

---

#### `trigger-port-release`

A port authority finalises the shipment by settling the escrow according to the inspection outcome.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment to release |

- Caller: a registered and active port authority.
- Shipment must be in `STATUS-INSPECTED`, not expired, and have no active dispute.
- Escrow routing:
  - Passed inspection (no contraband): escrow transferred to the exporter; status set to `STATUS-RELEASED`.
  - Failed inspection (no contraband): escrow refunded to the importer; status set to `STATUS-REJECTED`.
  - Contraband flagged: escrow transferred to the contract owner; status set to `STATUS-REJECTED`.
- Returns `(ok <passed-bool>)` on success.

---

### Dispute Management

---

#### `raise-dispute`

Either party raises a formal dispute, freezing the shipment at `STATUS-DISPUTED`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |
| `reason` | `string-ascii 256` | Written explanation of the dispute |

- Caller: the exporter or importer on the shipment.
- Allowed in any active pre-settlement state (Pending through Inspected).
- Only one dispute may be active per shipment at a time.
- Shipment must not be expired.
- Returns `(ok true)` on success.

---

#### `resolve-dispute`

A port authority issues a ruling that settles the escrowed funds and closes the dispute.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the disputed shipment |
| `resolution` | `string-ascii 256` | Written explanation of the ruling |
| `ruling` | `string-ascii 16` | One of: `"release"`, `"refund"`, or `"split"` |

- Caller: a registered and active port authority.
- Shipment must be in `STATUS-DISPUTED` and the dispute must be unresolved.
- Ruling effects:
  - `"release"` — full escrow transferred to the exporter.
  - `"refund"` — full escrow returned to the importer.
  - `"split"` — escrow divided equally (integer division; any odd micro-STX remainder stays in the contract).
- Sets shipment status to `STATUS-RELEASED`.
- Returns `(ok <ruling>)` on success.

---

### Cancellation and Timeout

---

#### `cancel-shipment`

The exporter cancels a shipment that has not yet been funded.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment to cancel |

- Caller: the exporter on the shipment.
- Shipment must be in `STATUS-PENDING` (no escrow funds held).
- Sets status to `STATUS-CANCELLED`.
- Returns `(ok true)` on success.

---

#### `claim-expired-refund`

The importer reclaims escrowed funds after the shipment deadline has passed without final settlement.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the expired shipment |

- Caller: the importer on the shipment.
- The current block height must exceed the shipment's `deadline`.
- Shipment must be in an active state with escrow still held (`STATUS-DUTY-HELD`, `STATUS-BOL-VERIFIED`, `STATUS-DUTY-PAID`, or `STATUS-INSPECTED`).
- Transfers the full escrow balance to the importer and sets status to `STATUS-CANCELLED`.
- Returns `(ok <refunded-ustx>)` on success.

---

### Read-Only Functions

---

#### `get-shipment`

Returns the full shipment record for a given ID, or `none` if not found.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

---

#### `get-bol-verification`

Returns the BOL verification record for a shipment, or `none` if not yet verified.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

---

#### `get-duty-payment`

Returns the duty payment record for a shipment, or `none` if not yet recorded.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

---

#### `get-inspection-report`

Returns the inspection report for a shipment, or `none` if not yet submitted.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

---

#### `get-dispute`

Returns the dispute record for a shipment, or `none` if no dispute exists.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

---

#### `get-port-authority-info`

Returns registration details for a port authority principal.

| Parameter | Type | Description |
|-----------|------|-------------|
| `who` | `principal` | Address to query |

---

#### `get-inspector-info`

Returns registration details for an inspector principal.

| Parameter | Type | Description |
|-----------|------|-------------|
| `who` | `principal` | Address to query |

---

#### `get-platform-fee-bps`

Returns the current platform fee in basis points.

---

#### `get-platform-fee-balance`

Returns the total accumulated platform fees (micro-STX) held in the contract.

---

#### `get-next-shipment-id`

Returns the shipment ID that will be assigned to the next `create-shipment` call.

---

#### `quote-escrow-deposit`

Computes the total STX deposit required for a given duty amount before calling `fund-escrow`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `duty-amount-ustx` | `uint` | Duty amount to quote |

Returns a tuple `{ duty: uint, fee: uint, total: uint }`.

---

#### `is-shipment-expired`

Returns `true` if the current block height has passed the shipment's deadline, `false` otherwise (or if the shipment does not exist).

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

---

#### `get-status-label`

Returns a human-readable string label for the current status of a shipment.

| Parameter | Type | Description |
|-----------|------|-------------|
| `shipment-id` | `uint` | ID of the shipment |

Possible return values: `"PENDING"`, `"BOL-VERIFIED"`, `"DUTY-HELD"`, `"DUTY-PAID"`, `"INSPECTED"`, `"RELEASED"`, `"DISPUTED"`, `"CANCELLED"`, `"REJECTED"`, `"UNKNOWN"`.

---

## Error Codes

| Code | Constant | Meaning |
|------|----------|---------|
| u100 | `ERR-NOT-OWNER` | Caller is not the contract owner |
| u101 | `ERR-NOT-FOUND` | Record does not exist |
| u102 | `ERR-ALREADY-EXISTS` | Record already exists (e.g. duplicate dispute) |
| u103 | `ERR-UNAUTHORIZED` | Caller does not have permission for this action |
| u104 | `ERR-INVALID-STATE` | Shipment is not in the required state for this operation |
| u105 | `ERR-INSUFFICIENT-FUNDS` | Escrow balance is zero or withdrawal balance is zero |
| u106 | `ERR-ALREADY-VERIFIED` | BOL has already been verified |
| u107 | `ERR-NOT-VERIFIED` | BOL has not been verified yet |
| u108 | `ERR-DUTY-NOT-PAID` | Duty has not been confirmed paid |
| u109 | `ERR-EXPIRED` | Shipment deadline has passed |
| u110 | `ERR-INVALID-PARAM` | A required parameter is missing, zero, or out of range |
| u111 | `ERR-ALREADY-RELEASED` | Shipment has already been released or settled |
| u112 | `ERR-DISPUTE-ACTIVE` | A dispute is already open on this shipment |
| u113 | `ERR-NO-DISPUTE` | No dispute record exists for this shipment |
| u114 | `ERR-NOT-INSPECTOR` | Caller is not a registered active inspector |
| u115 | `ERR-NOT-PORT-AUTHORITY` | Caller is not a registered active port authority |
| u116 | `ERR-BOL-MISMATCH` | Submitted BOL hash does not match the committed hash |

---

## Data Structures

### Shipment

The core record stored in the `shipments` map, keyed by `uint` shipment ID.

| Field | Type | Description |
|-------|------|-------------|
| `exporter` | `principal` | Creator of the shipment |
| `importer` | `principal` | Party responsible for duty payment |
| `port-authority` | `optional principal` | Assigned port authority |
| `inspector` | `optional principal` | Assigned customs inspector |
| `bol-hash` | `buff 32` | SHA-256 hash of the bill of lading |
| `cargo-desc` | `string-ascii 128` | Cargo description |
| `origin-port` | `string-ascii 32` | Origin port code |
| `destination-port` | `string-ascii 32` | Destination port code |
| `hs-code` | `string-ascii 16` | Harmonized System commodity code |
| `cargo-value-ustx` | `uint` | Declared cargo value (micro-STX) |
| `duty-amount-ustx` | `uint` | Required duty in escrow (micro-STX) |
| `escrow-balance` | `uint` | Current escrow balance held by contract (micro-STX) |
| `status` | `uint` | Current status code (see Status Codes) |
| `created-at` | `uint` | Block height at creation |
| `bol-verified-at` | `optional uint` | Block height when BOL was verified |
| `duty-paid-at` | `optional uint` | Block height when duty payment was confirmed |
| `inspected-at` | `optional uint` | Block height when inspection was submitted |
| `released-at` | `optional uint` | Block height when shipment was released or rejected |
| `deadline` | `uint` | Expiry block height |

### BOL Verification

Stored in `bol-verifications`, keyed by shipment ID.

| Field | Type | Description |
|-------|------|-------------|
| `verified-by` | `principal` | Authority or inspector who verified |
| `verified-at` | `uint` | Block height of verification |
| `bol-hash` | `buff 32` | Confirmed hash |
| `remarks` | `string-ascii 256` | Verification notes |

### Duty Payment

Stored in `duty-payments`, keyed by shipment ID.

| Field | Type | Description |
|-------|------|-------------|
| `paid-by` | `principal` | Who recorded the payment |
| `amount-ustx` | `uint` | Duty amount recorded (micro-STX) |
| `paid-at` | `uint` | Block height of confirmation |
| `receipt-ref` | `string-ascii 64` | External receipt reference |

### Inspection Report

Stored in `inspection-reports`, keyed by shipment ID.

| Field | Type | Description |
|-------|------|-------------|
| `inspector` | `principal` | Inspector who submitted the report |
| `inspected-at` | `uint` | Block height of inspection |
| `passed` | `bool` | Whether cargo passed inspection |
| `findings` | `string-ascii 512` | Detailed findings |
| `contraband-flag` | `bool` | Whether contraband was detected |

### Dispute

Stored in `disputes`, keyed by shipment ID.

| Field | Type | Description |
|-------|------|-------------|
| `raised-by` | `principal` | Party who raised the dispute |
| `raised-at` | `uint` | Block height when raised |
| `reason` | `string-ascii 256` | Stated reason |
| `resolved` | `bool` | Whether the dispute is resolved |
| `resolved-at` | `optional uint` | Block height of resolution |
| `resolution` | `optional string-ascii 256` | Resolution explanation |
| `ruling` | `optional string-ascii 16` | `"release"`, `"refund"`, or `"split"` |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- Node.js 18+ (optional, for off-chain scripting)
- [Stacks CLI](https://github.com/hirosystems/stacks.js) (optional, for mainnet deployment)

### Setting Up the Project

1. Install Clarinet by following the [official installation guide](https://docs.hiro.so/clarinet/getting-started).

2. Create a new Clarinet project or clone this repository:

   ```bash
   clarinet new customs-project
   cd customs-project
   ```

3. Place `Customs.clar` in the `contracts/` directory:

   ```bash
   cp /path/to/Customs.clar contracts/Customs.clar
   ```

4. Register the contract in `Clarinet.toml`:

   ```toml
   [contracts.Customs]
   path = "contracts/Customs.clar"
   clarity_version = 2
   epoch = "2.5"
   ```

5. Verify the project configuration:

   ```bash
   clarinet check
   ```

   A clean output with no errors confirms the contract is valid Clarity.

---

## Testing

Clarinet provides a local REPL and a testing framework using Vitest or Deno.

### Interactive REPL

```bash
clarinet console
```

Within the REPL, test individual function calls:

```clarity
(contract-call? .Customs register-port-authority 'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM "Port of Rotterdam")
(contract-call? .Customs create-shipment
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG
  0x68656c6c6f776f726c6468656c6c6f776f726c6468656c6c6f776f726c6468656c
  "Industrial machinery parts"
  "DEHAM"
  "USNYC"
  "8484.10"
  u1000000000
  u50000000
  u1440)
```

### Automated Tests

Place test files in the `tests/` directory. An example test file structure:

```typescript
// tests/Customs.test.ts
import { describe, expect, it } from "vitest";
import { Cl } from "@stacks/transactions";
import { initSimnet } from "@hirosystems/clarinet-sdk";

const simnet = await initSimnet();
const accounts = simnet.getAccounts();
const owner = accounts.get("deployer")!;
const exporter = accounts.get("wallet_1")!;
const importer = accounts.get("wallet_2")!;
const authority = accounts.get("wallet_3")!;

describe("Customs contract", () => {
  it("registers a port authority", () => {
    const result = simnet.callPublicFn(
      "Customs",
      "register-port-authority",
      [Cl.principal(authority), Cl.stringAscii("Port Authority Name")],
      owner
    );
    expect(result.result).toBeOk(Cl.bool(true));
  });

  it("creates a shipment and returns a valid id", () => {
    const result = simnet.callPublicFn(
      "Customs",
      "create-shipment",
      [
        Cl.principal(importer),
        Cl.buffer(new Uint8Array(32).fill(1)),
        Cl.stringAscii("Cargo description"),
        Cl.stringAscii("DEHAM"),
        Cl.stringAscii("USNYC"),
        Cl.stringAscii("8484.10"),
        Cl.uint(1_000_000_000),
        Cl.uint(50_000_000),
        Cl.uint(1440),
      ],
      exporter
    );
    expect(result.result).toBeOk(Cl.uint(1));
  });
});
```

Run the test suite:

```bash
clarinet test
```

---

## Deployment

### Testnet Deployment

1. Configure your testnet account in `settings/Testnet.toml` by adding your mnemonic or private key.

2. Deploy using the Clarinet deployment plan generator:

   ```bash
   clarinet deployments generate --testnet --low-cost
   ```

   Review the generated file under `deployments/` and then apply it:

   ```bash
   clarinet deployments apply --testnet
   ```

3. Alternatively, deploy directly with the Stacks CLI:

   ```bash
   stx deploy_contract Customs.clar Customs \
     --testnet \
     --fee 10000 \
     --nonce <your-nonce> \
     --privateKey <your-private-key>
   ```

### Mainnet Deployment

1. Generate a mainnet deployment plan:

   ```bash
   clarinet deployments generate --mainnet
   ```

2. Review all contract calls carefully, then apply:

   ```bash
   clarinet deployments apply --mainnet
   ```

3. After deployment, perform the following administrative setup as the contract owner:

   a. Register all participating port authorities:
   ```bash
   stx call register-port-authority <authority-address> "Authority Name" \
     --contract <your-address>.Customs --mainnet
   ```

   b. Register all customs inspectors with their associated port codes:
   ```bash
   stx call register-inspector <inspector-address> "Inspector Name" "PORTCODE" \
     --contract <your-address>.Customs --mainnet
   ```

   c. Optionally set the platform fee (default is 50 bps = 0.5 %):
   ```bash
   stx call set-platform-fee 50 \
     --contract <your-address>.Customs --mainnet
   ```

4. Verify the deployment by querying the contract state:

   ```bash
   stx call get-platform-fee-bps \
     --contract <your-address>.Customs --mainnet
   ```

### Post-Deployment Checklist

- Confirm `CONTRACT-OWNER` is the deploying address and that the private key is securely stored.
- Register at least one port authority before any shipments can progress beyond `STATUS-DUTY-HELD`.
- Register at least one inspector before any shipments can reach `STATUS-INSPECTED`.
- Decide on an appropriate `platform-fee-bps` value and set it before the first `fund-escrow` call.
- Establish an off-chain process for converting physical BOL documents to their SHA-256 hashes before submitting to `create-shipment`.
- Communicate the `deadline-blocks` policy to all parties — on Stacks mainnet, approximately 144 blocks equal one day.

---

## Security Considerations

- **BOL hash commitment** — the exporter commits the `bol-hash` at creation and it cannot be changed. Ensure the SHA-256 hash is computed over the canonical, unambiguous form of the BOL document before calling `create-shipment`.
- **Role management** — the contract owner is set permanently to `tx-sender` at deployment time via `define-constant`. Use a multisig or DAO-controlled address for the deployer in production environments.
- **Deadline selection** — set `deadline-blocks` conservatively. If the deadline passes before the workflow completes, only the importer can recover funds via `claim-expired-refund`; the exporter has no recourse without a dispute.
- **Contraband seizure** — escrowed funds flagged as contraband are transferred to `CONTRACT-OWNER`. Ensure the owner address is a known, auditable address.
- **Split remainder** — when a dispute is resolved with `"split"`, integer division may leave one micro-STX in the contract. This is by design and the amounts involved are negligible but should be acknowledged.
- **Platform fee accumulation** — the fee balance is stored separately from shipment escrow. Withdraw fees regularly to limit contract-held balance.
- **No upgradeability** — Clarity contracts are not upgradeable by default. Audit the contract thoroughly before mainnet deployment.

---

## License

This project is released under the MIT License. See `LICENSE` for full terms.