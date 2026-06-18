const { DynamoDBClient, PutItemCommand } = require("@aws-sdk/client-dynamodb");
const { marshall } = require("@aws-sdk/util-dynamodb");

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
  const search = event.queryStringParameters?.search || "gene editing";
  const pageSize = event.queryStringParameters?.pageSize || "10";

  const params = new URLSearchParams({
    "query.term": search,
    pageSize,
    format: "json",
    countTotal: "true",
  });

  const response = await fetch(`https://clinicaltrials.gov/api/v2/studies?${params}`);

  if (!response.ok) {
    return json(response.status, {
      error: "ClinicalTrials.gov search request failed",
      status: response.status,
    });
  }

  const data = await response.json();
  const now = new Date().toISOString();
  const expiresAt = Math.floor(Date.now() / 1000) + 86400;

  const trials = (data.studies || []).map((study) => {
    const protocol = study.protocolSection || {};
    const identification = protocol.identificationModule || {};
    const status = protocol.statusModule || {};
    const design = protocol.designModule || {};
    const conditions = protocol.conditionsModule || {};
    const sponsor = protocol.sponsorCollaboratorsModule || {};
    const conditionList = conditions.conditions || [];

    return {
      nctId: identification.nctId,
      title: identification.briefTitle || "Untitled trial",
      status: status.overallStatus || "Unknown",
      phase: design.phases?.join(", ") || "Not specified",
      conditions: conditionList,
      condition: conditionList[0] || null,
      sponsor: sponsor.leadSponsor?.name || "Unknown sponsor",
      cacheLevel: "summary",
      summaryCachedAt: now,
      expiresAt,
      source: "clinicaltrials-search",
    };
  }).filter((trial) => trial.nctId);

  await Promise.all(
    trials.map((trial) =>
      dynamo.send(
        new PutItemCommand({
          TableName: tableName,
          Item: marshall(trial, { removeUndefinedValues: true }),
        })
      )
    )
  );

  return json(200, {
    search,
    totalCount: data.totalCount || null,
    count: trials.length,
    cacheWritten: true,
    trials,
  });
};
