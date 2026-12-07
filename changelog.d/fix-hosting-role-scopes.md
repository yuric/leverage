### Security

- The hosting admin API and the teardown worker now run as roles of their
  own. The admin role holds no database rights and no invoke of app
  functions, and the teardown role holds no receipt-signing key. Only the
  deploy role holds the ECR repository-policy rights Lambda needs to
  grant itself a pull on a new app's repository.
