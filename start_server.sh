#!/bin/bash
echo -ne "\033]0;Local Server for Flutter\007"
PORT=55555

echo "Starting server in the current directory..."
echo "💡 For Flutter emulator use: http://10.0.2.2:$PORT/filename"
echo "❌ Press Ctrl+C to stop the server."
echo "--------------------------------------------------"

npx -y http-server -p $PORT --cors
