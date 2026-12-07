" Highlight C++ <format> replacement fields ({}, {0}, {:>8.2f}, {:{}}) like printf's cFormat.
" Escaped braces ({{ and }}) are highlighted too, the same way c.vim treats "%%".
syn match cFormat display "{{\|}}" contained containedin=cString,cCppString,cppString
syn match cFormat display "{\%(\d\+\|[A-Za-z_]\w*\)\=\%(:[^{}\"]*\%({[^{}\"]*}[^{}\"]*\)*\)\=}" contained containedin=cString,cCppString,cppString
