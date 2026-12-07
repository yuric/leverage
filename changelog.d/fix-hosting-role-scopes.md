### Security

- The hosting admin API and the teardown worker now run as roles of their
  own. The admin role holds no database rights and no invoke of app
  functions, and the teardown role holds no receipt-signing key. The deploy
  role no longer holds the unused ECR repository-policy rights.
