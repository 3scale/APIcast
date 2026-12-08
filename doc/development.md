## APIcast Development

### Code quality checks with Qlty

The project uses [Qlty](https://docs.qlty.sh/cli/quickstart) for checking code
quality (e.g. linting, code smells, style, complexity etc.).
The new PRs will be automatically checked by
[Qlty](https://qlty.sh/gh/3scale/projects/APIcast), but you can also run the
checks locally on your branch using:

```shell
qlty check
qlty smells
```

These commands will fetch issues in the changed files. To run the complete check
on all files, execute:

```shell
qlty check --all
qlty smells --all
```

Lua linting is covered by Qlty (`luacheck` plugin) and is configured via the
repository's `.luacheckrc` file.

Test coverage (collected with `luacov` and converted to `lcov` by
`luacov-reporter-lcov`) is published to Qlty from CircleCI by the `busted` and
`prove` jobs.

### Inspecting an element

```
ngx.log(ngx.DEBUG, require("inspect")(object))
```

### Liquid-lua

Clone [liquid-lua](https://github.com/3scale/liquid-lua) repo.

```
git clone https://github.com/3scale/liquid-lua
cd liquid-lua
```

Create the following *Dockerfile*

```
FROM ubuntu
USER root
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y \
    vim \
    lua5.2 \
    liblua5.2-dev \
    luarocks
RUN luarocks install lua-cjson 2.1.0-1
RUN echo 'alias lua=lua5.2' >> ~/.bashrc
ADD ./lib /home/development/lib
WORKDIR "/home/development"
CMD ["/bin/bash"]
```

Run the following:

```
docker build --tag lua_test .
docker run --name luatest -d lua_test sleep infinity
docker exec -it luatest /bin/bash
$ vi test01.lua
[paste one of the examples from https://github.com/3scale/liquid-lua]
$ lua test01.lua
```
