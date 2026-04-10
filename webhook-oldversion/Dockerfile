# Use an official Node.js runtime as a parent image
FROM node:18-slim

# Set the working directory in the container
WORKDIR /usr/src/app

# Bundle app source
COPY webhook_server.js .

# Expose the port the app runs on
EXPOSE 8443

# Define the command to run your app
CMD [ "node", "webhook_server.js" ]

