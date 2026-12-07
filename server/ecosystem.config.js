module.exports = {
  apps: [
    {
      name: 'ipforcall',
      script: './server.js',
      cwd: '/var/www/ipforcall',
      node_args: '--max-old-space-size=128',
      max_memory_restart: '160M',
      restart_delay: 2000,
      kill_timeout: 4000,
      pmx: false,
      deep_monitoring: false,
      env: {
        PORT: 8788,
        BIND_HOST: '127.0.0.1',
        NODE_ENV: 'production'
      }
    }
  ]
};
