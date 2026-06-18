# CRISPR Trial Landscape and Eligibility Comparator

A Next.js clinical-trial explorer backed by a local AWS-style serverless stack.
The application searches ClinicalTrials.gov, caches trial summaries and details
in DynamoDB, and exposes the data through API Gateway and Lambda.

## Architecture

```text
Browser
  -> Next.js API routes
  -> LocalStack API Gateway
     -> trial-search-dev Lambda
     -> trial-detail-dev Lambda
  -> DynamoDB TrialCache
  -> ClinicalTrials.gov API on a cache miss
```

The Next.js API falls back to ClinicalTrials.gov directly when the configured
LocalStack API is unavailable.

## Repository Layout

```text
app/                         Next.js pages and API routes
lib/clinicalTrials.ts        Trial fetching, fallback, and normalization
lambdas/trial-search/        Search Lambda source and dependencies
lambdas/trial-detail/        Detail/cache Lambda source and dependencies
scripts/rebuild-localstack-trials.sh
                             Local infrastructure rebuild script
```

Generated Lambda zip files, `node_modules`, API responses, and `.env.local` are
not committed.

The rebuild script configures Lambda containers to reach LocalStack through
`http://localhost.localstack.cloud:4566`, which LocalStack makes available to
containers it creates on macOS and Linux. Set `DYNAMODB_ENDPOINT` before
running the script if your Docker networking requires a different endpoint.

## Prerequisites

- Node.js 20 or newer
- Docker Desktop
- LocalStack CLI
- AWS CLI
- `zip`

## Local Setup

1. Install the frontend dependencies:

   ```bash
   npm install
   ```

2. Start Docker Desktop, then start LocalStack:

   ```bash
   localstack start -d
   ```

3. Rebuild the complete local AWS stack:

   ```bash
   npm run localstack:rebuild
   ```

   The script installs Lambda dependencies, creates deployment zip files, and
   creates or updates:

   - IAM role `lambda-role`
   - DynamoDB table `TrialCache`
   - TTL on the `expiresAt` attribute
   - Lambda functions `trial-search-dev` and `trial-detail-dev`
   - API Gateway REST API `trial-api-dev`
   - `GET /trials`
   - `GET /trials/{nctId}`
   - API Gateway stage `dev`

4. Copy the printed `API_BASE_URL` into `.env.local`:

   ```env
   TRIAL_API_BASE_URL=http://your-api-id.execute-api.localhost.localstack.cloud:4566/dev
   ```

5. Start Next.js:

   ```bash
   npm run dev
   ```

6. Open [http://localhost:3000/search](http://localhost:3000/search).

## API Examples

Replace the value below with the URL printed by the rebuild script:

```bash
export API_BASE_URL=http://your-api-id.execute-api.localhost.localstack.cloud:4566/dev

curl "$API_BASE_URL/trials?search=sickle&pageSize=5"
curl "$API_BASE_URL/trials/NCT06351462"
```

The search Lambda writes summary records to `TrialCache`. The detail Lambda
returns a cached detail record when available; otherwise it fetches the study
from ClinicalTrials.gov and caches it for 24 hours.

## LocalStack Persistence

If LocalStack persistence is disabled, its resources disappear when the
container is recreated. Run `npm run localstack:rebuild` to restore the entire
stack. If API Gateway receives a new API id, update `.env.local` with the newly
printed URL and restart the Next.js development server.

## Moving to Real AWS

The Lambda handlers already use normal AWS credentials when
`DYNAMODB_ENDPOINT` is not configured. A real AWS deployment still needs its
own infrastructure deployment process, real IAM policies, API Gateway CORS and
security review, monitoring, and production environment variables.
