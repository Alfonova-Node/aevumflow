FROM node:22-slim
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev
COPY server.js ./
ENV PORT=8801
EXPOSE 8801
CMD ["node", "server.js"]
