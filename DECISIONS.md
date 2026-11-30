# Architecture Decision Log

Each entry records an important technical choice: what we chose, why, the alternatives we considered, and what it costs us.
New decisions get the next number. If a decision is changed later, the old entry stays and gets marked **Superseded by ADR-NNN**.

Statuses: **Proposed** (waiting for Jeff) · **Accepted** · **Superseded**

---

## ADR-001: Next.js (App Router) with TypeScript for the whole application

- **Status:** Accepted (2026-11-23)
- **Decision:** a single Next.js application, using the App Router, serves both the pages and the server logic. TypeScript runs in strict mode.
- **Why:** one language and one codebase is easier for one person to learn and maintain. Server Components and Server Actions mean we rarely need to write a separate API.
- **Alternatives:** a separate React frontend plus an Express or Fastify API (two apps to deploy and keep in sync); Remix or React Router (good, but smaller ecosystem and not Jeff's preference).
- **Tradeoffs:** Next.js changes fairly quickly. We keep business logic out of Next.js-specific files (see ADR-007), so framework upgrades only touch a thin layer.

## ADR-002: PostgreSQL as the only database

- **Status:** Accepted (2026-11-23)
- **Decision:** PostgreSQL holds all structured data. Later it also holds background jobs (ADR-009) and full-text search indexes.
- **Why:** it is reliable, well understood, and handles money (`numeric` and `bigint`), JSON and full-text search. Using one database means one thing to back up.
- **Version:** PostgreSQL 18 (the `postgres:18-alpine` image) locally, in CI and in production, so all three behave the same.
- **Alternatives:** SQLite (simpler, but weaker when several people write at once and harder to scale to multiple households); MySQL (fine, but Postgres has better tooling for what we need).

## ADR-003: Prisma as the ORM

- **Status:** Accepted (2026-11-23)
- **Decision:** Prisma defines the schema, generates type-safe database code, and manages migrations.
- **Why:** the `schema.prisma` file is the easiest way to read the whole data model in one place, which matters while Jeff is learning. Its migration workflow (`prisma migrate dev` / `prisma migrate deploy`) is well documented.
- **Alternatives:** Drizzle (lighter and closer to SQL, with excellent performance, but harder for a beginner to read); Kysely (a query builder only, with no schema management).
- **Prisma 7 specifics:** the client is generated into `src/generated/prisma`, connects through the `@prisma/adapter-pg` driver, and the CLI reads `prisma.config.ts`, which loads `.env` the same way Next.js does.
- **Tradeoffs:** some advanced queries (reports, full-text search) will need raw SQL through `prisma.$queryRaw`, using parameters and never string concatenation.

## ADR-004: Better Auth for authentication

- **Status:** Accepted (2026-11-23)
- **Decision:** Better Auth (self-hosted, running inside our app, with its data in our Postgres database), using:
  - email and password, with secure password hashing;
  - database-backed sessions in HttpOnly, Secure, SameSite=Lax cookies;
  - its `organization` plugin as the base for **households**, memberships and invitations;
  - its built-in rate limiting.
- **Why:** it supports everything we need for the MVP and leaves room for later additions (OAuth, passkeys, two-factor authentication) without changing the data model.
- **Alternatives:** Auth.js / NextAuth (discourages password logins and has no built-in invitations); Lucia (now just a learning resource, no longer a library); a hosted service such as Clerk or Auth0 (not self-hosted, and it costs money).
- **Rules:** public sign-up is **disabled**. Accounts are created only by the first-run setup command or by accepting an invitation.

## ADR-005: Zod for validation

- **Status:** Accepted (2026-11-23)
- **Decision:** every Server Action and route handler checks its input with a Zod schema before doing anything else. The same schemas are reused by the forms in the browser, but **the server check is the one that counts**.

## ADR-006: Tailwind CSS and shadcn/ui for the interface

- **Status:** Accepted (2026-11-23)
- **Decision:** Tailwind for styling; shadcn/ui components (built on Radix primitives, which handle accessibility) copied into `src/components/ui`; Lucide icons throughout.
- **Why:** accessible building blocks we own and can restyle, rather than a heavy component library that dictates our look.

## ADR-007: Code organized in layers, with household scoping enforced in one place

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - `src/app/`: pages and Server Actions only. Kept thin.
  - `src/server/services/`: business rules (for example "transfer budget"). These are plain TypeScript and easy to test.
  - `src/server/data/`: the **only** code that talks to Prisma. Every household function requires a `WorkspaceContext` (the user ID, household ID and role) and filters by `workspaceId`. _(Renamed from `HouseholdContext` / `householdId` in Milestone 2, see ADR-017.)_
  - `src/server/auth/`: functions that check the session and permissions (`requireUser()`, `requireWorkspace()`, `can()`, `assertCan()`).
- **Why:** if a page forgets to check permissions, the data layer still refuses to return another household's data. A lint rule will block importing Prisma anywhere outside `src/server/data/`.
- **Later option:** PostgreSQL Row-Level Security as a second layer of protection, before any commercial launch.

## ADR-008: Money stored as whole cents

- **Status:** Accepted (2026-11-23)
- **Decision:** money is stored as a whole number of cents in `BigInt` columns (for example `amountCents`), with a currency code on the household. All calculations use whole numbers. Converting to dollars happens only for display. Splitting an amount uses a "largest remainder" method so the parts always add back up to the original total exactly.
- **Why:** floating-point numbers can't represent amounts like $0.10 exactly, and the rounding errors build up over many calculations.
- **Alternative:** Postgres `numeric` with a decimal library (also correct, but whole cents are simpler to reason about and test).

## ADR-009: Background jobs only when needed, using pg-boss

- **Status:** Accepted (2026-11-23). Planned for Milestone 7.
- **Decision:** when reminders and email arrive, a separate `worker` container runs pg-boss, which stores its job queue in Postgres.
- **Why:** reliable retries and scheduling without adding Redis or another server.

## ADR-010: Deployment with Docker Compose on a dedicated Ubuntu VM, behind the existing Nginx Proxy Manager

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - A dedicated Ubuntu Server LTS VM on Jeff's Proxmox host.
  - Docker Compose runs three services: `app` (Next.js standalone), `db` (Postgres) and, later, `worker`.
  - The **existing** Nginx Proxy Manager on the same Proxmox host handles HTTPS (Let's Encrypt) and forwards requests to the VM's app port over the internal network.
  - The app port is restricted by the VM firewall (UFW, plus Docker's `DOCKER-USER` chain) to Nginx Proxy Manager's IP. Postgres is never published outside Docker's internal network.
  - DNS is managed at GoDaddy.
- **Why:** uses what Jeff already runs, with no second public proxy.
- **Watch out for:** Docker's published ports bypass UFW by default. We handle this explicitly (see `DEPLOYMENT.md`).

## ADR-011: The public URL is set at runtime, never at build time

- **Status:** Accepted (2026-11-23)
- **Decision:** `APP_URL` is a **server-only** environment variable, read when the app runs. We never use a `NEXT_PUBLIC_` variable for the domain, because Next.js copies those into the browser JavaScript at build time. Any code that needs a full link (invites, password resets, emails, auth callbacks) calls a single helper, `absoluteUrl(path)`. Links inside the app are relative (`/projects/123`).
- **Why:** changing the domain should only mean editing `.env` and restarting, not rebuilding. See `DOMAIN_MIGRATION.md`.

## ADR-012: Uploaded files are private, behind an authorization check

- **Status:** Accepted (2026-11-23). Built in Milestone 3.
- **Decision:** files are saved to a Docker volume outside `public/`, under random IDs (never the user's filename). Downloads go through a route that checks the household and permissions before streaming the file. A `StorageProvider` interface (`put`, `get`, `delete`) has a local-disk implementation now, and can get an S3-compatible one later.
- **Limits:** file types are checked by content, not just by extension; there is a per-file size limit; SVG and HTML are rejected as uploads.

## ADR-013: Testing tools

- **Status:** Accepted (2026-11-23)
- **Decision:** Vitest for unit and integration tests; a real Postgres database in Docker for database and authorization tests (no fake database); Playwright for end-to-end tests; GitHub Actions runs everything on each pull request.

## ADR-014: Git workflow

- **Status:** Accepted (2026-11-23)
- **Decision:** `main` always works. Each step happens on a short-lived branch and is merged through a pull request that Jeff reviews. CI must pass before merging. Releases are tagged `vMAJOR.MINOR.PATCH`, and the VM deploys a specific tag, so rolling back means redeploying the previous tag.

## ADR-015: Branding kept out of the logic

- **Status:** Accepted (2026-11-23)
- **Decision:** the product name, tagline and logo live in a single `src/config/brand.ts` file and a few environment variables. The domain lives only in `APP_URL`. Database records, table names and IDs never contain "BeamHaven" or the domain. The technical identifier `beamhaven` appears only in infrastructure names (the Compose project and the Docker image), which are easy to rename.

## ADR-016: Next.js 16 with Cache Components, and cautious dependency updates

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - Use Next.js 16 as generated by `create-next-app`, with `cacheComponents` and `partialPrefetching` on, which is the framework's recommended setup. Pages are dynamic by default, and we cache deliberately with `"use cache"`.
  - Use Node.js 24 LTS (`.node-version`), which `fnm` and GitHub Actions both read.
  - Install new packages with a cut-off date about two weeks back (`npm install --before=<date>`).
- **Why:** a release that's only days old is where both bugs and supply-chain attacks concentrate. On the first install, a package published a minute earlier was not yet even downloadable.
- **Known issue:** `npm audit` reports 7 moderate findings, all from one denial-of-service bug in `minimatch`, which is pulled in by the ESLint tooling. That code only runs on a developer's machine and in CI, never in the deployed app. We'll pick up the fixed version at the next dependency update once it is two weeks old.

## ADR-017: Leave room for contracting companies and client portals

- **Status:** Accepted (2026-11-23)
- **Context:** Jeff may later market BeamHaven to small construction and contracting companies. They would create projects and bids and give their clients a portal into their project.
- **Decision:** don't build any of it yet, but don't block it:
  - Better Auth's organization is treated as a generic **workspace**. In the interface it is called a household, but nothing in the data assumes a homeowner, and a workspace could later have a type such as `household` or `company`.
  - Permissions stay in one `can(context, action, resource)` function (ADR-007), so a project-scoped **client** role can be added later.
  - Every table stays scoped by workspace (`workspaceId`; in code a household is a _workspace_). Records a client might later see (projects, budget, files, schedule) also carry their `projectId`, so access can be narrowed to one project.
  - Bids should grow out of the quote, commitment and budget models, rather than a parallel system.
- **Not decided:** billing, public sign-up and the client portal's design. Each needs Jeff's go-ahead first.

## ADR-018: How sign-in works

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - The sign-in form sends the email and password from the browser to Better Auth's own endpoint (`/api/auth/sign-in/email`), so its rate limits and cross-site request checks apply. Server Actions that call Better Auth directly skip those checks, so we don't use them for signing in.
  - `src/proxy.ts` redirects visitors who have no login cookie straight to `/sign-in`. That's only for speed: the real check is `requireUser()` on the server, which looks the session up in the database. The page content in the app shell waits behind it.
  - The first account is created by `npm run create-first-account` (run with `tsx`, which runs TypeScript files directly). It refuses to run once any account exists.
  - The client IP used for rate limiting is read only from `X-Real-IP`, and only when `TRUST_PROXY=true`, because Nginx Proxy Manager overwrites that header with the real address, so visitors can't fake it. To check during Milestone 2.5: that NPM sets it.
  - Integration and end-to-end tests use a separate database named `<your database>_test`, which they create and empty themselves. They refuse to empty any database whose name doesn't end in `_test`.
- **Why:** these keep the safety checks in Better Auth's hands, and make it impossible for a test run to wipe the data you use with `npm run dev`.

## ADR-019: Households in the database

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - Better Auth's organization plugin provides households, stored in the `workspaces`, `memberships` and `invitations` tables, with our own roles `owner`, `member` and `viewer` (a database check refuses anything else).
  - Nobody can create a household from the browser. The setup command creates the first one, and the migration gave any existing account (Jeff's) its own household with them as owner.
  - Deleting a household through Better Auth is switched off.
  - Which household someone is working in comes from their session's active household if they still belong to it, otherwise their oldest one. `resolveWorkspaceContext()` is the only code that builds a `WorkspaceContext`, after checking membership.
  - Better Auth's own permission list only covers its endpoints (inviting and managing people: owners only). Rules for BeamHaven's records live in `can()`.
- **Why:** it reuses Better Auth's tested membership and invitation code, while keeping every rule we write in one place and every query scoped by `workspaceId`.

## ADR-020: Invitations, reset links, rate limits and the Content-Security-Policy

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - **Invitations:** an owner creates an invitation in Settings and copies its link (`APP_URL/invite/<id>`) to send by hand. The id is long and random, works once, and expires after 7 days. Inviting the same email again cancels the older link. Accepting creates the account and the membership; someone who already has an account signs in first and then joins.
  - **Password resets without email:** an owner can make a one-time reset link (24 hours) for someone whose only household is theirs. The server admin can make one for anyone with `npm run password-reset-link -- <email>`, for when the only owner is locked out. The token is stored the way Better Auth's own "forgot password" stores it, so Better Auth checks it, uses it up, and signs the person out everywhere.
  - **Rate limits:** Better Auth limits sign-in, password reset and password change to 5 attempts a minute per visitor. Our own actions have a small in-memory limiter: accepting invitations allows 10 per 15 minutes per visitor, and creating links allows 30 an hour per owner. Counts live in memory, which suits a single server and resets on restart.
  - **Content-Security-Policy:** scripts, styles, images, fonts and connections come only from this site, nothing may frame the app, and forms only submit to this site. Inline scripts are allowed (`'unsafe-inline'`).
- **Why `'unsafe-inline'`:** Next.js and our theme script use inline scripts. The strict alternative, a nonce per request, makes every page fully dynamic and loses the instant-loading shell. React escapes everything it displays and we never insert user content as raw HTML, which is the main defence against injected scripts. Revisit if the app ever shows untrusted HTML.
- **Later, with email (an open question):** send invitation and reset links by email, and add a self-service "forgot password" page.

## ADR-021: How the server runs BeamHaven

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - One `Dockerfile` makes two images. `app` holds only Next.js's standalone server (about 340 MB, no build tools or source). `ops` holds the full toolset for migrations and admin commands, and only runs when asked.
  - `docker-compose.yml` runs `db`, then `migrate` (`prisma migrate deploy`, then exits), then `app`, which starts only if the migration succeeded. `db` has no published port. `app` is published only on the VM's LAN address, and the firewall (UFW plus a `DOCKER-USER` rule, because Docker's ports skip UFW) lets only Nginx Proxy Manager connect.
  - For now the VM clones the public GitHub repo and builds the images itself. Milestone 10 moves builds to GitHub Actions with versioned images, for one-step rollbacks.
  - Staging uses the real address, `beamhaven.thehoschak.com`, and becomes production after the test data is wiped.
  - Backups: `scripts/server/backup.sh` (a `pg_dump` plus a tar of uploads, kept 14 days on the VM) and `restore.sh` (asks you to type RESTORE first). Off-site copies wait for Milestone 10, since there is no backup destination yet.
  - CI builds both images and starts the stack on every pull request.
- **Why:** each piece stays small and replaceable. The website image carries nothing it doesn't need. Migrations run before every start. Building on the VM is the simplest thing that works while there's one server.

## ADR-022: Records, measurements and private photo storage (Milestone 3)

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - **Composite foreign keys** `(id, workspace_id)` on every household table, so the database itself refuses links between households (see `docs/DATA_MODEL.md`). The code still checks first and answers 404.
  - **Measurements** are typed as text (`12' 4 1/2"`, `10ft`, `3.76 m`) and parsed by `src/lib/units.ts` into whole millimetres, with the unit that was typed. They are shown to the nearest ⅛ inch or in metres. Floor and wall areas are worked out when shown and labelled "estimate"; they're never stored.
  - **Photos** go to `POST /api/uploads` (a route handler, not a Server Action: Server Actions accept only 1 MB by default, and the route can refuse an oversized upload before reading it). The route checks the household and role, that the request came from our own address, a rate limit (300 an hour per person), and the size. The type is read from the file's first bytes (JPEG, PNG, WebP, HEIC, AVIF); SVG, HTML and anything else are refused.
  - **Storage:** a `StorageProvider` interface with one implementation, the local disk (`STORAGE_LOCAL_PATH`, a Docker volume on the server). Keys are `<workspaceId>/<random hex>`, never from the file name. Files are written to a temporary name and then renamed, so a half-written file is never served.
  - **Downloads** go through `GET /api/files/<id>`, which answers 404 unless the file belongs to the viewer's household, and sends `nosniff`, a locked-down Content-Security-Policy and a private cache header.
  - Deleting a project or room deletes its photos' records and bytes. The activity history (`activity_events`) is written by the services and never deleted.
- **Why:** the database refusal is a second lock behind the code. Text input for lengths matches how people read a tape measure. Checking file contents, not names, is what stops a disguised script from being served back to a browser. An S3-compatible provider can be added later behind the same interface.

## ADR-023: How the budget is built (Milestone 4)

- **Status:** Accepted (2026-11-23)
- **Decision:**
  - **One source of truth for the math:** `src/server/services/budget-math.ts` holds every formula from `docs/BUDGET_DEFINITIONS.md` as plain functions with no database, each tested, including the worked example step by step. The data layer only gathers the facts per line; totals for a room, category, project or household are always sums of lines.
  - **The database guards the money rules too:** a deferred trigger refuses an expense whose allocations don't add up to its total; triggers refuse changing or deleting transfers and adjustments; CHECK constraints keep amounts' signs right; composite foreign keys keep everything inside one household.
  - **Transfers lock the source line** (`SELECT … FOR UPDATE`) while checking what's available, so two transfers at once can't both overdraw it. Payments lock the expense the same way.
  - **Splitting money** uses the largest-remainder method (`splitByWeights` in `src/lib/money.ts`), so a split is always exact to the cent. Rows left blank on an expense share the rest evenly.
  - **Locking in** is a button (Jeff's choice), not automatic.
  - **Receipts** reuse the Milestone 3 storage. PDFs are accepted for receipts only (detected by their first bytes) and are always sent as downloads.
  - Paid status is calculated from payments rather than stored, so it can never disagree with them.
- **Why:** money mistakes are the costliest kind, so each rule is enforced twice (code and database), and the math is kept in one small, heavily tested file.

## ADR-024: Contractors are vendors with more details (Milestone 5)

**Date:** 2026-11-23. **Status:** accepted.

**Context.** The budget (Milestone 4) already records a "shop or supplier" (a `Vendor`) on commitments and expenses. Contractors need a directory with license, insurance and a log, and their bills need to show up on their page.

**Decision.**

- A `Contractor` row points at one `Vendor`, and the **name lives on the vendor**. Adding a contractor whose name matches an existing shop or supplier takes that record over, so earlier bills appear on the contractor's page. Renaming the contractor renames the vendor. Deleting a contractor keeps the vendor, because bills in the budget still name it.
- Links between records always include the household (composite foreign keys). Optional ones use `RESTRICT`, and the services clear them before deleting the other side, because `SET NULL` on a composite key would also clear `workspace_id`.
- Documents (license, insurance certificate, warranty paperwork) are attachments with purpose `document`: photos or PDFs, checked by their contents like receipts.
- License, insurance and warranty dates show a warning from 30 days before they run out. There are no email reminders yet (no email is set up, ADR-020).

**Consequences.** One place for a contractor's money, with no copying of names. A typo in an old bill's shop name stays a separate vendor until it's corrected there.

## ADR-025: The "Post & Beam" logo

- **Status:** Accepted (2026-11-23)
- **Decision:** the mark is a gable roof resting on one long beam that runs past two posts, drawn on the same 24-unit grid and 2-unit stroke as our Lucide icons, in spruce. In the app it sits on a spruce rounded-square tile (`BrandMark`), and the same drawing makes the favicon, `icon.svg` and the Apple touch icon. The wordmark is the product name in Geist semibold with slightly tight letter spacing, so it still comes from `brand.name` and changes with it. The bare mark is kept in `docs/brand/mark.svg`.
- **Why:** Jeff chose it from four directions (Post & Beam, Callout, Two-bowl B, Fanlight). It reads clearly at 16 pixels and doesn't depend on the name, which is still provisional (ADR-015). The roof, beam and posts tie it to the "Beam" in the name and to timber framing.

## ADR-026: Quotes and contracts share one commitment (Milestone 5)

**Date:** 2026-11-23. **Status:** accepted.

**Context.** A quote that gets approved and then becomes a signed contract is the same money. If each made its own commitment, the budget would count it twice, or someone would have to remember to delete one.

**Decision.**

- Approving a quote creates a commitment (source `quote`) for its latest revision. A contract from that quote **takes the same commitment over** (source `contract`, the contract amount). Deleting the contract hands it back to the quote at the quote's price.
- Change orders are ordinary commitments (source `change_order`) with a link to the contract.
- Contractor payments are expenses linked to those commitments, with an optional stage (deposit, progress, final), and payments against the expenses. No separate payment table.
- The budget's own commitment page refuses to change or delete these commitments and sends people to the quote or contract instead.
- Approving, turning down, reopening a turned-down quote and taking an approval back need `budget:approve`; everything else needs `records:edit`.
- Quote and contract rows are locked (`SELECT … FOR UPDATE`) while they change, so two people deciding at once can't both win.

**Consequences.** The budget formulas in `docs/BUDGET_DEFINITIONS.md` didn't change. A quote can't be repriced once decided; reopen it (or take the approval back) first.

## ADR-027: Room estimates fill in budget estimates, from a reusable price list (Milestone 5, part 3)

**Date:** 2026-11-23. **Status:** accepted. Jeff asked for flooring (price per sq ft, pick the rooms) and paint estimates, and chose to add them, with a price list, sales tax and quote comparison, to Milestone 5.

**Decision.**

- One calculator with four measures (floor, walls, ceiling, around the room), so flooring, tile, paint, ceilings and trim are all the same feature. Presets only fill in the form.
- Prices live on a household **price list** and estimates link to them, so changing a price updates every estimate that uses it.
- An estimate writes only the budget line's **estimate**, never its plan. The plan is still Jeff's decision; the estimate shows up in the forecast until a quote or contract is agreed (`docs/BUDGET_DEFINITIONS.md`).
- Numbers are recalculated when anything they depend on changes, and stored on the budget lines then, rather than worked out each time the budget is read. That keeps the budget's own queries unchanged.
- The arithmetic is a pure module (`src/lib/room-estimate.ts`) with integer millimetres and cents throughout, tested against hand calculations.
- Sales tax is one household rate on materials only. Different rates per item, and tax on labor, can come later if needed.

**Consequences.** Rooms are assumed to be rectangles; anything else gets a typed size. Recalculating on every change is a little more work when saving a room or a price, which is fine at household scale.

## ADR-028: Materials are household records with a status you set (Milestone 6, part 1)

**Date:** 2026-11-23. **Status:** accepted.

**Decision.**

- A material belongs to the household and can point to a project, a room, both or neither. Deleting a project or room keeps the material (it's still a real thing you may own) and only drops the link.
- The supplier is a **Vendor**, the same record expenses and contractors use, found by the name typed.
- The status is set by hand. Orders (part 2) will move it to Ordered and Delivered on their own, but it can always be changed back by hand, because things are often bought before they're recorded here.
- Quantities are whole thousandths and prices whole cents, so there are no floats anywhere. The price on a material is only what you **expect** to pay; the price actually paid is saved on the order item, so it never changes when the store's price does.

**Consequences.** A material adds nothing to the budget by itself. Money arrives with orders in part 2, through the existing commitments and expenses.

## ADR-029: Orders commit money per budget line, and their bill uses it up (Milestone 6, part 2)

**Date:** 2026-11-23. **Status:** accepted.

**Context.** One order often covers items charged to different budget lines (tile on the Flooring line, grout on Materials), plus one shipping charge and one tax amount. Until now each commitment was used up only by expenses linked to it as a whole, so one bill could only use up one commitment.

**Decision.**

- An order makes **one commitment per budget line** it touches (source `order`, unique per order and line). Each one is that line's items, plus the order's tax and shipping **shared out by item value** to the cent (evenly if every item is $0). The commitments are kept in step every time the order is saved.
- The bill is **one expense** with an allocation per line and kind (item, tax, shipping). Each allocation can now point to a commitment (`expense_allocations.commitment_id`). "Invoiced" for a commitment = expenses linked to it as a whole + allocations linked to it. An allocation with no link of its own still follows its expense's link, so every earlier record means what it meant before.
- The price paid is saved on the **order item**, so later changes to the material's expected price change nothing.
- Once the bill is recorded, the order and its bill are **locked**: change neither until the bill is removed. The bill can't be edited, deleted or refunded from the budget pages; returns and refunds come through the order in part 3.
- Deliveries are recorded by item and can't add up to more than was ordered. A material on an order moves from Considering or Selected to **Ordered**, and to **Delivered** once everything ordered has arrived. A status set by hand further along is left alone.
- An order row is locked (`SELECT … FOR UPDATE`) while it, its deliveries or its bill change.

**Consequences.** The formulas in `docs/BUDGET_DEFINITIONS.md` are unchanged; only "linked to a commitment" now also covers a single allocation. A material on an order, and a budget line with order items, can't be deleted.

## ADR-030: Returns lower the order's commitment, and their refund uses it up (Milestone 6, part 3)

**Date:** 2026-11-23. **Status:** accepted.

**Decision.**

- A return is recorded on the order, **after its bill**: before that, the order itself is changed to what's being kept. Only what has arrived (and not already gone back) can be returned.
- The **usual refund** is the returned items at the price paid, plus their share of the line's tax. The amount the store actually gave back can be typed instead: less (a restocking fee), more (shipping refunded too, or a fee given back later), or 0. It can never be more than the items' lines can give back, so a line never refunds more than it cost.
- The refund is a **negative expense against the bill** (rule 8), split per line and kind, each part linked to that line's order commitment, and the commitment goes **down** by the same part. So committed, spent and the forecast all fall by the refund, and "not yet invoiced" stays at $0. A refund received is a negative payment.
- Because of this an order's commitment may reach **$0** (the database check now allows that for order commitments only).
- A material moves to **Returned** once everything ordered of it has gone back; removing the return moves it back. While anything has been returned, the bill and the deliveries the items came in stay.
- The refund's expense is changed only from the order, like the bill.

**Consequences.** The formulas in `docs/BUDGET_DEFINITIONS.md` are unchanged. Cancelling items that never arrived isn't a return; change the order before the bill instead.

## ADR-031: Milestones group a project's tasks; tasks can wait on others (Milestone 7, part 1)

**Date:** 2026-11-23. **Status:** accepted.

**Decision.**

- A **milestone** is a stage of one project, with an optional target date. A task can be in one milestone of its own project. The database enforces that: the task's foreign key includes the project (`(milestone_id, project_id, workspace_id)`), and a check refuses a milestone on a task with no project.
- A milestone's progress ("3 of 5 tasks done") and whether it's late or done are **worked out from its tasks**, never stored.
- A task can **wait on** any other task in the household (across projects too). A task is **blocked** while anything it waits on isn't done. That is shown, not stored as a status, so it clears by itself.
- A blocked task can be started but **not marked done**. Reopening a task later doesn't undo tasks that were already finished after it.
- **Loops are refused**, however long. The check follows every wait from the other task; the household's dependencies are locked while it runs (`pg_advisory_xact_lock`), so two people can't close a loop at the same moment.
- Deleting a milestone keeps its tasks on the project. Deleting a project takes its milestones; tasks that stay (because they're also in a room) leave their milestone. Deleting a task removes its waits.

**Consequences.** No dates are moved automatically when something is late; that's for the calendar (part 2) to show.

## ADR-032: The calendar reads each record's own date; appointment times are wall-clock (Milestone 7, part 2)

**Date:** 2026-11-23. **Status:** accepted.

**Decision.**

- **Appointments** (an appointment, inspection, delivery window or anything else) are their own records: a calendar day plus an optional start and end time stored as `"HH:MM"` text. That's the time on the clock where the house is, so there's nothing to convert and daylight saving can't move it. A check makes sure an end has a start and comes after it. Only an inspection can be marked passed or failed (a database check, and the form drops the result for anything else).
- An appointment can point at a project, a room and a contractor of the same household. Deleting any of those keeps the appointment and clears the link.
- The **calendar is not a table**. It's put together when the page loads from each record's own date: appointments, tasks by due date, milestone target dates, deliveries that arrived, orders' expected dates (until everything has arrived), and unpaid bills by due date. Nothing is copied, so nothing can get out of step.
- Each household has a **time zone** (`workspaces.time_zone`, starting as `UTC`), set by an owner in Settings. Settings offers the device's own zone while it's still `UTC`. It's used for "today" now, and for reminder times in part 3.
- Views: month (a grid on tablets and laptops, a list of busy days on phones), week, a 30-day agenda, and the tasks and milestones list from part 1. Each project shows its next four weeks.

**Consequences.** Appointments don't repeat; that can come later if it's missed. If the household moves time zones, appointment times stay as typed, which is what people expect of a paper calendar.

## ADR-033: In-app reminders, written by a pg-boss worker from the calendar (Milestone 7, part 3)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-009 and ADR-032.

**Decision.**

- A **worker** container (`npm run worker`, the `ops` image) runs pg-boss. pg-boss keeps its queue and schedule in our database, in its own `pgboss` schema, which it creates and upgrades itself; Prisma's migrations don't touch it. pg-boss makes sure each 15-minute run happens once, even if two workers are started.
- Each run looks at every household. From **7 AM household time** it adds reminders for what's on the calendar **tomorrow** (appointments, inspections, delivery windows, tasks due, milestone targets, orders expected) and for **bills due today or in the next 3 days**. Finished, passed or paid things are skipped.
- **Who:** a task given to a household member goes to that person alone; everything else goes to owners and members. Viewers get none, since they can't act on them.
- A reminder belongs to one person, with a copy of the title and link. One per person, thing and day (a unique key), so a run can be repeated safely and a restart costs nothing.
- In the app: a bell with the unread count in the sidebar and phone top bar, and a Reminders page where people mark their own reminders read.
- The worker reads the calendar through a **read-only system context** (`systemWorkspaceContext`, viewer role, no person). It's the one exception to "contexts come only from `resolveWorkspaceContext()`", and services that change records refuse it.

**Consequences.** No email or push notifications yet: those can be added as new pg-boss jobs once email is set up (ROADMAP). Reminder timing isn't configurable per person yet. If the worker is down, the website works and reminders catch up when it's back (for that day's window).

## ADR-034: A document library with numbered versions, separate from attachments (Milestone 8, part 1)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-012 (private files).

**Decision.**

- The **Files** page is a library of **documents**: plans, renderings, permits, contracts, manuals, warranties, inspection reports, invoices and other papers. Each has a name, a category, notes and optional links to a project, room and contractor in the same household.
- A document is a list of **versions**, numbered 1, 2, 3… Uploading a new file adds the next number and makes it current; earlier versions are kept and can still be downloaded. Two uploads at the same moment can't get the same number (the document's row is locked while numbering, and a unique key backs it up). A version uploaded by mistake can be removed, but never the last one: delete the document instead.
- Files are checked the same way as receipts: a photo or a PDF, the type read from the contents, the size limit applied, stored under a random key and only served through the household-checked download route. PDFs are always downloaded, never opened inside BeamHaven.
- Uploads go through `/api/documents` (like `/api/uploads`, with an origin check and a rate limit) because Server Actions limit request size.
- Receipts, contractor licenses and quote PDFs **stay attached to their records** (no copying or moving). The Files search also looks through those attachments' file names and captions and links to where each one is kept, so one search finds everything.
- Deleting a project, room or contractor keeps its documents and clears the link.

**Consequences.** A document can only link to one project, room and contractor; tags can come later if that's too limiting. PDFs have no in-page preview, which is the safe choice (a PDF opened on our address could run scripts in some viewers). Floor plans and renderings are documents in those categories, so they get versions too.

## ADR-035: Design boards with ordered items, preferred and approved (Milestone 8, part 2)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-012 (private files).

**Decision.**

- **Inspiration** holds design boards. A board has a name, notes, and an optional room and project in the same household. Deleting the room or project keeps the board and clears the link.
- A board's **items** come in four kinds:
  - an **image**, which must have a picture;
  - a **product**, with an optional picture, brand, model or SKU, web link, and a link to a tracked material;
  - a **color**, which must have a color, stored as `#rrggbb`, plus a brand and paint code;
  - a **finish**, which can have a picture, a color, or both.
- Database checks back up these rules. Pictures are photos only, checked by their contents (no PDFs, no SVG). Links must be `http` or `https` and open in a new tab without passing on where they came from.
- **Preferred** marks a favourite while you're still choosing. **Approved** is the decision, and records who approved it and when. Anyone who can edit can set or clear either one. Approving or taking an approval back is written to the activity history.
- **Order:** each item has a position. You can drag an item by its handle with a mouse, pen or finger, using pointer events rather than HTML drag and drop, which doesn't work on iPads. Each item also has **earlier** and **later** buttons, which work from a keyboard and without JavaScript. A drag sends the whole new order. The server only accepts it if it names exactly the board's current items; otherwise it says the board changed and shows the latest order. The board's row is locked while items are added or reordered.
- New items go through `/api/boards/items`, which checks the origin and applies a rate limit, because pictures can be large. Edits, flags, moves and removals are Server Actions.

**Consequences.** An item's kind and picture can't be changed after it's added: remove it and add it again. Boards aren't shared outside the household; that waits for the client portal idea (ADR-017).

## ADR-036: Progress photos are ordinary photos with a phase and a day (Milestone 8, part 3)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-012.

**Decision.**

- Progress photos are the photos already on projects and rooms, so there's no new table. A photo gains two optional fields:
  - a **phase**: before, during or after the work;
  - **taken on**: the day the photo was taken.
- Database checks allow these fields only on photos, and the phase only as one of those three values. Existing photos start as "not sorted".
- On a project or room, photos are grouped by phase, oldest first. A photo is placed by the day it was taken when that's known, and otherwise by when it was uploaded.
- When uploading, you can pick the stage for the new photos. Each photo's details (caption, stage, day taken) can be changed afterwards.
- **Before and after:** once there's at least one photo of each, a comparison shows a before photo laid over an after photo. A slider wipes between them. It's an ordinary range input, so it works with a keyboard and a screen reader. Two pickers choose which photos to compare; the defaults are the first before photo and the latest after photo.
- Property photos stay a plain gallery.

**Consequences.** The day taken isn't read from the photo's EXIF data. That would mean parsing uploaded files more deeply, and phones often strip EXIF anyway. It could be added later as a suggestion. The comparison works best when both photos are taken from the same spot.

## ADR-037: Home is built from existing records, and the activity feed reads the existing history (Milestone 9, part 1)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-028 (calendar) and the activity history from Milestone 3.

**Decision.**

- **Home** replaces its placeholder with five panels, all worked out when the page is opened, so nothing new is stored:
  - **Budget**: the household's current budget, spent, still to pay and left to plan, with one bar (paid, billed but not paid, still expected). It uses the same totals as the Budget page (`docs/BUDGET_DEFINITIONS.md`).
  - **Needs attention**: tasks that are overdue or due today, bills and deliveries due within the next 7 days (or late), and quotes waiting for a decision. Overdue things come first, then by day. Done tasks, paid bills and delivered orders are left out.
  - **This week**: the calendar from today through the next six days.
  - **Active projects**: projects that are planning, in progress or on hold, each with its budget (when it has budget lines) and its next milestone.
  - **Recent activity**: the ten latest events.
- Quick actions on Home: add an expense (once there's a budget), and add a photo or task to the most recently changed project.
- **Activity** (`/activity`) lists the whole household's history, newest first, 50 at a time, with an "Older" link and a filter by kind of record. Each event links to its record. When a record has a "deleted" event, every event about it loses its link, since there's nothing left to open.
- "Today" is the household's day, in its time zone (ADR-028).

**Consequences.** Some records are logged on their project or contractor rather than on themselves (quotes, for example), so the feed links there. Deleting a project doesn't write a "deleted" event yet, so older events about a deleted project still link to it and show "not found". Everything is read on each visit; if Home gets slow with years of data, we can narrow the look-back (now one year) or cache it.

## ADR-038: Search uses plain database matching, one kind of record at a time (Milestone 9, part 2)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.**

- **Search** (`/search`, linked from the top of the sidebar and the phone's top bar) looks through projects, rooms, properties, tasks, milestones, expenses, contractors, quotes, contracts, warranties, materials, orders, appointments, files, design boards and the things on them.
- It matches each record's names and notes, ignoring upper and lower case, plus a few names kept on related records: a contractor's business name, an expense's or order's vendor, and a quote's contractor.
- A query is split into words, and a record matches when **every word** appears in one of its fields, in any order. One-letter words are ignored, and at most six words are used. Queries are capped at 100 characters.
- Results are grouped by kind, at most 8 per kind. Within a kind, a title that contains all the words comes first. A thing on a design board opens its board.
- Every household member, viewers included, can search, because everyone can already see every record (ADR-007). Each query is scoped to the household like every other one, and Prisma passes the words as parameters, so symbols such as `%` or quotes are just text.

**Why not PostgreSQL full-text search?** It would need a migration with search columns and indexes on many tables, and it handles partial words (like "plumb" for "plumber") poorly. A household has hundreds or a few thousand records, so simple matching is fast enough and finds partial words. If it gets slow, the `pg_trgm` extension can add indexes for exactly this kind of matching without changing how search behaves.

**Consequences.** There's no ranking by relevance beyond the simple rule above, and file contents (inside a PDF, for example) aren't searched, only titles and notes.

## ADR-039: Reports are CSV downloads and print-ready pages, not generated PDFs (Milestone 9, part 3)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.**

- **Reports** (`/reports`, under Library in the navigation) lets you pick all projects or one, then:
  - download **CSV spreadsheets** of budget lines, expenses or tasks;
  - open a **printable project report**: status and dates, the budget numbers, the budget by category, milestones, open tasks and expenses.
- CSV files come from `/api/reports/<budget|expenses|tasks>?project=<id>`. Only household members get a file; an unknown report or another household's project is "not found" (404), like every other record. Files aren't cached.
- CSV details, in `src/lib/csv.ts`, which has unit tests:
  - Amounts are plain numbers in dollars (`1234.56`), so spreadsheets can add them up.
  - Days are `2026-11-24`.
  - The file starts with a byte-order mark so Excel reads accents correctly.
  - Text that starts with `=`, `+`, `-` or `@` gets a leading apostrophe. Otherwise a spreadsheet could run it as a formula ("CSV injection"), for example an expense described as `=HYPERLINK(…)`.
- For one project, the expenses export adds that project's share of each expense, since one expense can be split across projects. The numbers come from the same budget calculations as the Budget pages (`docs/BUDGET_DEFINITIONS.md`).
- **PDF:** the report page is laid out for printing. "Print or save as PDF" opens the browser's print dialog, and when printing, the app's navigation and buttons are hidden.

**Why not make PDFs on the server?** That needs either a PDF library, which means laying everything out a second time, or a headless browser in the container, which is large and a security risk. Every browser Jeff uses (Safari on Mac and iPad, Chrome) already saves a page as a PDF.

**Consequences.** How the PDF looks depends a little on the browser. There's no scheduled or emailed report. A household-wide printable summary can be added later in the same way.

## ADR-040: In-app notifications are written when someone else does something that involves you (Milestone 9, part 4)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-033 (reminders).

**Decision.**

- A new **notifications** table holds one row per person per event. It stores who it's for, who did it, what happened, a link inside the app, and whether it's been read. The person's name is looked up when it's shown, as in the activity history.
- Four kinds, each written right after the change is saved:
  - **A task is given to you** (a new task, or a change of who it's for).
  - **A task you made, or that's yours, is finished.** This is written only when it turns done, not each time it's saved.
  - **A quote you entered is approved or turned down.**
  - **Something is approved on a design board you started.**
- **Never to yourself.** Only to people who are still members of the household, so nothing reaches someone who has left. The same person never gets two for one event, for example when they both made the task and were assigned it.
- **Where:** the bell in the sidebar and the phone's top bar now counts unread notifications and reminders together, and opens a **Notifications** page with two lists: "From your household" and "Reminders". The old `/reminders` address sends you there. "Mark all read" clears both. Each person only ever sees and marks their own.
- Viewers get notifications too (for example a task given to them), since they can read every record.
- Database checks allow only the four kinds and in-app links.

**Consequences.** No email or push yet: like reminders, those wait for email to be set up. Comments and @-mentions don't exist yet, so they don't notify. Notifications aren't cleared automatically; if the list grows large, a later job can delete read ones older than, say, six months.

## ADR-041: Backups keep 7 daily, 4 weekly and 12 monthly copies, with an encrypted off-site copy through restic (Milestone 10, part 1)

**Date:** 2026-11-24. **Status:** accepted. Builds on the Milestone 2.5 backup script.

**Decision.**

- **Retention:** `scripts/server/prune-backups.sh` keeps the newest backup of each of the last 7 days, 4 weeks and 12 months, and deletes the rest. Before, nothing was ever deleted, so the disk would eventually fill.
- **Off-site:** if `RESTIC_REPOSITORY` is set in `.env`, `backup.sh` copies the new backup and `.env` with **restic**, through `scripts/server/offsite.sh`:
  - restic encrypts on the VM before anything leaves it, and only sends what changed;
  - it runs in a pinned `restic/restic` container, so nothing is installed on the VM;
  - it works with Google Cloud Storage (Jeff's choice, 2026-11-24), Backblaze B2, or a mounted NAS/USB folder. For Google Cloud, a service account limited to one bucket signs in with a key file, `gcs-key.json`, which sits next to `.env`, is kept out of Git, and is mounted read-only;
  - the off-site copies keep the same 7/4/12, grouped by host and tag. Restic groups by file path by default, and our file names change every night, so the default would never delete anything;
  - every Sunday, `restic check` reads back 5% of the data, to catch a copy that can't be read.
- **Status and warning:** every run writes `backups/status/last-backup.json`, including when it fails. The app reads it (read-only mount) and shows owners a warning on Home when the last good backup is over 48 hours old, a run failed, the off-site copy failed, or no backup has ever finished. Settings → Backups shows the details. Only owners see it, because only they can fix it.

**Why restic and not rsync or rclone?** It encrypts by default, keeps many versions without storing each in full, and has its own retention and checking commands. rsync would copy unencrypted files and need its own retention.

**Consequences.**

- The restic password is the only way to open the off-site copies, so it has to be saved in Jeff's password manager.
- The app container receives all of `.env` (as before), which now includes the restic password. The app never uses it. Keeping one `.env` is simpler; it could be split later.
- B2 storage costs a little each month (a few GB at about $6 per TB).
- If `RESTIC_REPOSITORY` isn't set, nothing changes except local retention.

## ADR-042: The worker has a health check, logs have a size cap, and everything starts again after a reboot (Milestone 10, part 2)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.**

- **Worker health:** every 30 seconds, the worker touches a heartbeat file, but only if it can reach the database. Docker's health check marks the worker unhealthy when the file is more than 2 minutes old. Before, a stuck worker looked fine.
- **Log size:** every container uses Docker's `local` log driver, capped at 5 files of 20 MB. Before, logs could grow until the disk was full.
- **Reboots:** containers already use `restart: unless-stopped`, and Docker starts at boot on Ubuntu. Jeff tests this once on the VM (`PRODUCTION_CHECKLIST.md`).

**Consequences.** `docker compose ps` now shows app, db and worker as healthy. The heartbeat file lives in the container's `/tmp`, so nothing is written to the data volumes.

## ADR-043: Restores and the test-data wipe recreate the database, and both keep a copy first (Milestone 10, part 3)

**Date:** 2026-11-24. **Status:** accepted. Builds on ADR-041.

**Decision.**

- **`restore.sh` now recreates the database** (drop, then create empty) before loading the backup. Before, it used `pg_restore --clean`, which removes tables one by one. Our test of a restore over a running database showed that this fails: the job queue (pg-boss) keeps its statistics in partitioned tables, which `--clean` can't drop. Recreating the database avoids that, and leaves nothing from before the restore behind.
- **Before it replaces anything, `restore.sh` saves the current database** to `backups/before-restore/`. That way, restoring the wrong file can be undone.
- **`wipe-test-data.sh`** clears everything for a fresh start before real use:
  - it asks you to type `WIPE`;
  - it takes a backup and moves it to `backups/before-wipe/`;
  - it recreates the database, empties the uploads, runs the migrations, and starts everything again.
- The nightly clean-up only looks at the top of `backups/`, so it never deletes the safety copies in those two folders. They're removed by hand when no longer needed.
- **`restore-check.sh`** only reads. It checks:
  - the health page;
  - how many logins, households, projects, expenses and files there are, plus the newest expense, for a person to compare with what they remember;
  - that every file the database knows about is on disk.
- `PRODUCTION_CHECKLIST.md` lists what has to be true before real use, including a restore test on a temporary VM.
- CI runs the wipe, the restore over a running database, and the restore check against the real Docker stack.

**Consequences.** A restore briefly leaves the database empty. If loading the backup then fails, the database stays empty until another restore succeeds. The safety copy from `before-restore/` is there for exactly that. The safety copies take disk space until deleted.

## ADR-044: BeamHaven installs on a phone as a web app, without an offline mode (Milestone 12, part 1)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.** A web app manifest (`src/app/manifest.ts`) and three icons in `public/` let BeamHaven be added to a phone or tablet home screen, where it opens full screen. iPhones and iPads also get `apple-mobile-web-app-capable`. There is **no service worker**, so no offline mode: the data lives on the server, and an offline copy would need its own sync and conflict rules.

**Consequences.** Nothing to install from an app store, and updates arrive with `update.sh` as usual. Without a connection the app shows the browser's usual offline page.

## ADR-045: A private calendar link per person, holding only a hash of its secret (Milestone 12, part 1)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.** Settings has **Calendar on your phone**, which makes a link like `<APP_URL>/api/calendar/<secret>` for Apple, Google or Outlook to subscribe to. Calendar apps can't sign in, so the 32 random bytes in the address are the key.

- Only the SHA-256 of the secret is stored (`calendar_feeds`), so the link is shown once. Making a new link replaces the old one; **Turn off** deletes it.
- Every request checks that the person still belongs to the household, so the link stops when they leave.
- The feed holds the same entries as the Schedule page (appointments, task due dates, milestones, deliveries and bills), from 90 days back to about 13 months ahead, in the household's time zone. Each entry keeps a stable ID, so calendars update it rather than adding copies.
- The route is rate-limited per address (120 an hour), and answers 404 for any unknown link.

**Consequences.** Anyone given the link can read the calendar until it's replaced. Calendar apps check every few hours, so changes are not instant.

## ADR-046: An allowance is a budget line that materials are chosen against (Milestone 12, part 1)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.** Rather than a new kind of record, any budget line can serve as an allowance. A material gets an optional `budgetLineId`; the line's page shows the allowance (its current budget), what the chosen materials are expected to cost, what's left, and what the options still being considered would add. Definitions are in `docs/BUDGET_DEFINITIONS.md`. The check sits beside the budget math and changes none of it, so nothing is counted twice.

**Consequences.** Amounts are before tax, from each material's expected price. A line in another project can't be chosen, and moving a material to another project clears the link.

## ADR-047: A punch list per project, with open, fixed and signed-off items (Milestone 12, part 1)

**Date:** 2026-11-24. **Status:** accepted.

**Decision.** `PunchItem` belongs to a project, optionally to a room and a contractor, and can hold photos and PDFs (attachments with `punch_item_id`). Its status moves open → fixed (the contractor says it's done) → signed off (someone in the household checked it), and it can be reopened. We record when it was fixed and signed off, and who signed it off. The items are deleted with their project; a deleted room or contractor only loses the link. The `attachments_one_target_check` constraint now includes `punch_item_id`.

**Consequences.** In Milestone 13 a client role can be allowed to see a project's punch list without new tables.

## ADR-048: GitHub builds the server images; the VM downloads them, and can update itself

**Date:** 2026-11-30. **Status:** accepted.

**Context.** `update.sh` rebuilt both images on the VM every time: several minutes of `npm ci` and `next build`, on the machine that serves the site. Jeff also wanted updates to happen without logging in.

**Decision.**

- After every CI check passes on `main`, a `publish` job builds the `app` and `ops` images with a layer cache and pushes them to GitHub's container registry as `ghcr.io/yeffo-boop/beamhaven-app:<commit>` and `…-ops:<commit>`. The packages are public, like the code; they hold no secrets, because the build needs none.
- With `IMAGE_REPO` in `.env`, `update.sh` downloads only the layers that changed and tags them as the `beamhaven-app:local` / `beamhaven-ops:local` names Compose already uses, so `docker-compose.yml` and every everyday command stay the same. Without it, `update.sh` builds on the VM as before (`--build` forces that).
- The VM **pulls**; GitHub never connects to it. A cron job runs `update.sh --auto` every 15 minutes. It only acts when `main` has a new commit **and** its images exist, which means CI passed. Like every update, it takes a backup first.
- `--auto` holds back any version that adds a database migration until Jeff runs `update.sh` himself, unless `AUTO_UPDATE_MIGRATIONS=yes`. If an automatic update doesn't come up healthy, it switches back to the previous version and skips that commit until a newer one arrives.
- `update.sh --rollback` switches code and images back to the version before the last update. It doesn't touch the database; undoing a migration means restoring the backup taken before it (`BACKUP_AND_RECOVERY.md`). The images of the current and previous versions are kept on the VM for this; older ones are removed.
- `tests/server/update-flow.sh` runs the whole flow in CI against a throwaway registry.

**Alternatives.** Watchtower restarts containers when an image changes, but it takes no backup, doesn't run migrations in order, and can't hold back database changes; it is also no longer maintained. GitHub pushing to the VM (SSH from Actions, or a webhook) would mean opening the VM to the internet and storing a key at GitHub.

**Consequences.** An update takes about a minute instead of several. A merged pull request reaches the server within about 25 minutes (CI, then the next cron run), unless it changes the database. The images are built for x86-64 (`amd64`), which the VM must be. Each automatic update also takes a backup, so busy days keep more backups (pruning still keeps one per day).
