FROM node:18-alpine

WORKDIR /usr/src/app

COPY package*.json ./
RUN npm install --production

COPY descheduler.js .

CMD ["node", "descheduler.js"]
