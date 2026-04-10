# kubernetes-scheduler

## step 1 

Save `openssl.cnf`: Copy the content of openssl.cnf from the file above and save it to a local file named openssl.cnf in your ~/mtp1 directory.


## step 2 Generate Certificate Authority (CA):

    openssl genrsa -out ca.key 2048
    openssl req -new -x509 -key ca.key -out ca.crt -days 365 -subj "/CN=My Webhook CA"


## step 3 Generate Server Key & Certificate (with SAN):



    openssl genrsa -out tls.key 2048
    openssl req -new -key tls.key -out tls.csr -config openssl.cnf
    openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out tls.crt -days 365 -extensions v3_req -extfile openssl.cnf


## step 4 Create the Kubernetes Secret:

    kubectl create secret tls pod-logger-webhook-tls --cert=tls.crt --key=tls.key 

    
# Part 2: Build and Push Docker Image

## step 5 

Save `webhook_server.js` and `Dockerfile`: Save the content of webhook_server.js and Dockerfile (from above) into your ~/mtp1 directory.

## step 6 

Build and Push the Image: (Note: I'm using the tag :v2 to avoid caching issues)
  


    docker build -t saurabhbalke/pod-logger-node:v2 .
    docker push saurabhbalke/pod-logger-node:v2



# Part 3: Deploy and Test the Webhook

## step 7 

Get Your `caBundle` String:


    cat ca.crt | base64 -w 0
    
  `This will print a very long string. **Copy this entire string.**`

## step 8 Prepare `webhook_resources.yaml` :

- Copy the content of webhook_resources.yaml from above.

- Save it to a local file named webhook_resources.yaml.

- Edit the file: Find the line caBundle: use the updated caBundle string from terminal 

## step 9 Apply the Kubernetes Manifests:


    kubectl apply -f webhook_resources.yaml

## step 10

Watch the Pod Start: In one terminal, run this. It will wait for the pod to start and then show its logs.

Bash

    kubectl logs -l app=pod-logger-webhook -f
    
Wait until you see the message: `Webhook server starting on :8443...`

# Part 4: Final Test

Run the Test Pod: In a second terminal, create a pod in the application namespace:

Bash

# Delete any old test pod
    kubectl delete pod test-pod -n application --now --ignore-not-found

# Create the new one
    kubectl run test-pod --image=nginx -n application

Check Your Logs: Look at your first terminal (the kubectl logs one). You should see: Webhook server starting on :8443... Received /mutate request. Pod: test-pod, Namespace: application Pod is in target namespace 'application'. Adding schedulerName.

Verify the Mutation: In your second terminal, run this command to prove the scheduler was assigned:

Bash

    kubectl get pod test-pod -n application -o jsonpath='{.spec.schedulerName}'

**The output should be:**
 my-custom-scheduler
