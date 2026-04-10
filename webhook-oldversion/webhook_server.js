// Final Node.js HTTPS server for a Kubernetes Mutating Webhook
// This server:
// 1. Logs pod creation events.
// 2. Adds a JSONPatch to mutate pods in the 'application' namespace.
// 3. Assigns them to 'my-custom-scheduler'.

const https = require('https');
const fs = require('fs');
const url = require('url'); // <-- FIX: Import the 'url' module

// --- Server Configuration ---
const options = {
  key: fs.readFileSync('/etc/webhook/certs/tls.key'),
  cert: fs.readFileSync('/etc/webhook/certs/tls.crt')
};
const PORT = 8443;
const CUSTOM_SCHEDULER_NAME = 'my-custom-scheduler';
const TARGET_NAMESPACE = 'application';

// --- Webhook Logic ---
function handleMutate(req, res) {
  let body = [];
  req.on('data', (chunk) => {
    body.push(chunk);
  });
  
  req.on('end', () => {
    try {
      const requestBody = Buffer.concat(body).toString();
      if (!requestBody) {
        console.log('Received empty body');
        res.writeHead(400);
        res.end('Empty body');
        return;
      }

      // Parse the AdmissionReview request
      const admissionReview = JSON.parse(requestBody);
      const request = admissionReview.request;
      const pod = request.object;

      if (!pod || !pod.metadata) {
        console.log('Received request for an object without metadata.');
        allowRequest(res, request.uid);
        return;
      }
      
      console.log(`Received /mutate request. Pod: ${pod.metadata.name}, Namespace: ${pod.metadata.namespace}`);

      // --- MUTATION LOGIC ---
      let patchOps = [];
      if (pod.metadata.namespace === TARGET_NAMESPACE) {
        console.log(`Pod is in target namespace '${TARGET_NAMESPACE}'. Adding schedulerName.`);
        patchOps.push({
          op: 'add',
          path: '/spec/schedulerName',
          value: CUSTOM_SCHEDULER_NAME
        });
      } else {
         console.log(`Pod is in namespace '${pod.metadata.namespace}', not '${TARGET_NAMESPACE}'. No mutation needed.`);
      }

      // --- Send the response ---
      if (patchOps.length > 0) {
        // Send a "patch" response
        const patchBase64 = Buffer.from(JSON.stringify(patchOps)).toString('base64');
        respondWithPatch(res, request.uid, patchBase64);
      } else {
        // Send a simple "allow" response
        allowRequest(res, request.uid);
      }

    } catch (e) {
      console.error('Error processing request:', e.message);
      res.writeHead(500);
      res.end('Internal server error');
    }
  });
}

// Helper to send a simple "allow" response
function allowRequest(res, uid) {
  const admissionResponse = {
    uid: uid,
    allowed: true
  };
  sendResponse(res, admissionResponse);
}

// Helper to send a "patch" response
function respondWithPatch(res, uid, patchBase64) {
  const admissionResponse = {
    uid: uid,
    allowed: true,
    patch: patchBase64,
    patchType: 'JSONPatch'
  };
  sendResponse(res, admissionResponse);
}

// Helper to construct the final AdmissionReview
function sendResponse(res, admissionResponse) {
  const admissionReviewResponse = {
    apiVersion: 'admission.k8s.io/v1',
    kind: 'AdmissionReview',
    response: admissionResponse
  };
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(admissionReviewResponse));
}


// --- Start Server ---
const server = https.createServer(options, (req, res) => {
  // --- FIX: Parse the URL and check the pathname ---
  const parsedUrl = url.parse(req.url);
  if (req.method === 'POST' && parsedUrl.pathname === '/mutate') {
    // --- This is the correct path ---
    handleMutate(req, res);
  } else {
    console.log(`Received non-POST or non-/mutate request: ${req.method} ${req.url}`);
    res.writeHead(404);
    res.end('Not Found');
  }
});

server.listen(PORT, () => {
  console.log(`Webhook server starting on :${PORT}...`);
});

server.on('error', (err) => {
  console.error('Server error:', err);
});

