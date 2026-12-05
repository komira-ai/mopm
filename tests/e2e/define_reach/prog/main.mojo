from reach import body_read, generic_read, module_read


def main():
    print("body:", body_read())
    print("module:", module_read())
    print(generic_read[Int]())
