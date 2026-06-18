const { DynamoDBClient, GetItemCommand, PutItemCommand } = require("@aws-sdk/client-dynamodb");
const { marshall, unmarshall } = require("@aws-sdk/util-dynamodb");

const tableName = process.env.TRIAL_CACHE_TABLE || "TrialCache";
const dynamoEndpoint = process.env.DYNAMODB_ENDPOINT;

const dynamo = new DynamoDBClient({
  region: process.env.AWS_REGION || "us-east-1",
  ...(dynamoEndpoint
    ? {
        endpoint: dynamoEndpoint,
        credentials: {
          accessKeyId: "test",
          secretAccessKey: "test",
        },
      }
    : {}),
});

function json(statusCode, body) {
  return {
    statusCode,
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  };
}

exports.handler = async (event) => {
  const nctId = event.pathParameters?.nctId;

  if (!nctId) {
    return json(400, { error: "Missing nctId path parameter" });
  }

  const cached = await dynamo.send(
    new GetItemCommand({
      TableName: tableName,
      Key: marshall({ nctId }),
    })
  );

  if (cached.Item) {
    const cachedTrial = unmarshall(cached.Item);

    if (cachedTrial.cacheLevel === "detail") {
      return json(200, {
        cacheHit: true,
        trial: cachedTrial,
      });
    }
  }

  const url = `https://clinicaltrials.gov/api/v2/studies/${encodeURIComponent(nctId)}`;
  const response = await fetch(url);

  if (!response.ok) {
    return json(response.status, {
      error: "ClinicalTrials.gov detail request failed",
      nctId,
      status: response.status,
    });
  }

  const study = await response.json();
  const protocol = study.protocolSection || {};
  const identification = protocol.identificationModule || {};
  const status = protocol.statusModule || {};
  const design = protocol.designModule || {};
  const conditions = protocol.conditionsModule || {};
  const sponsor = protocol.sponsorCollaboratorsModule || {};
  const description = protocol.descriptionModule || {};
  const eligibility = protocol.eligibilityModule || {};

  const trial = {
    nctId: identification.nctId || nctId,
    title: identification.briefTitle || "Untitled trial",
    officialTitle: identification.officialTitle || null,
    status: status.overallStatus || "Unknown",
    phase: design.phases?.[0] || "Not specified",
    conditions: conditions.conditions || [],
    sponsor: sponsor.leadSponsor?.name || "Unknown sponsor",
    briefSummary: description.briefSummary || null,
    eligibilityCriteria: eligibility.eligibilityCriteria || null,
    cacheLevel: "detail",
    cachedAt: new Date().toISOString(),
    expiresAt: Math.floor(Date.now() / 1000) + 86400,
  };

  await dynamo.send(
    new PutItemCommand({
      TableName: tableName,
      Item: marshall(trial, { removeUndefinedValues: true }),
    })
  );

  return json(200, {
    cacheHit: false,
    trial,
  });
};
