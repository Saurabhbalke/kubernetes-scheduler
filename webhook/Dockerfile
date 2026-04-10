FROM node:18-slim

WORKDIR /usr/src/app

# Install dependencies first (layer cache efficient)
COPY package*.json ./
RUN npm install --production

# Copy server code
COPY webhook_server.js .

EXPOSE 8443

CMD ["node", "webhook_server.js"]
