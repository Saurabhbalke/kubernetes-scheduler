# Use the official Node.js 18 image
FROM node:18-alpine

# Set the working directory in the container
WORKDIR /usr/src/app

# Copy package.json and package-lock.json
# (package-lock.json will be created by `npm install`)
COPY package*.json ./

# Install dependencies
RUN npm install

# Copy the application code
COPY analyzer.js .

# Command to run the application
CMD [ "node", "analyzer.js" ] 